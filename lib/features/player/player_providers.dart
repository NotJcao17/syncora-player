import 'dart:async';
import 'dart:io';
import 'package:audio_service/audio_service.dart';
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:syncora_android/syncora_android.dart';

import '../../core/diagnostics/diagnostic_log.dart';
import '../../core/extraction/extraction_provider.dart';
import '../../core/settings/app_settings_store.dart';
import '../../core/utils/connectivity_service.dart';
import '../../data/apis/deezer_provider.dart';
import '../../data/local_db/database_provider.dart';
import '../../data/apis/deezer_api.dart';
import '../../data/local_db/daos/folder_dao.dart';
import '../../data/local_db/daos/playlist_dao.dart';
import '../../data/local_db/daos/saved_album_dao.dart';
import '../../data/supabase/supabase_playlist_repository.dart';
import '../../data/supabase/supabase_providers.dart';
import '../../data/sync/sync_service.dart';
import '../auth/local_mode_provider.dart';
import 'audio_engine/audio_engine_factory.dart';
import 'audio_focus_service.dart';
import 'os_controls/home_widgets.dart';
import 'os_controls/syncora_audio_handler.dart';
import 'os_controls/windows_media_controls.dart';
import 'player_models.dart';
import 'radio/radio_service.dart';
import 'syncora_player_controller.dart';
import 'unplayable_track_log.dart';
import '../../data/local_db/daos/downloaded_track_dao.dart';

/// Toggle de Configuración para radio/cola infinita (Fase 7.B, D-10):
/// activada por defecto. Persistido por dispositivo (`AppSettingsStore`).
final radioEnabledProvider = NotifierProvider<BoolSettingNotifier, bool>(
  () => BoolSettingNotifier(AppSettingsStore.radioEnabledKey, true),
);

/// Duración del crossfade (Fase 7.D.5, off / 2s / 4s / 6s en Configuración).
/// `Duration.zero` == "off" (default, conservador). Persistido por
/// dispositivo (`AppSettingsStore`).
final crossfadeDurationProvider = NotifierProvider<CrossfadeDurationNotifier, Duration>(
  CrossfadeDurationNotifier.new,
);

class CrossfadeDurationNotifier extends Notifier<Duration> {
  @override
  Duration build() => Duration(
        seconds: ref.watch(appSettingsStoreProvider).getInt(AppSettingsStore.crossfadeSecondsKey) ?? 0,
      );

  void set(Duration value) {
    state = value;
    ref.read(appSettingsStoreProvider).setInt(AppSettingsStore.crossfadeSecondsKey, value.inSeconds);
  }
}

AudioHandler? _globalAndroidAudioHandler;

bool get _isTestEnv {
  try {
    final name = WidgetsBinding.instance.runtimeType.toString();
    return name.contains('Test') || name.contains('Automated');
  } catch (_) {
    return true;
  }
}

/// Provider principal del controlador de reproducción.
///
/// Gestiona la única fuente de la verdad del reproductor ([SyncoraPlayerController])
/// y acopla los adaptadores del sistema operativo (`audio_service` en Android,
/// `smtc_windows` en Windows).
final syncoraPlayerControllerProvider =
    ChangeNotifierProvider<SyncoraPlayerController>((ref) {
  final engine = createAudioEngine(
    fadeDurationGetter: () => ref.read(crossfadeDurationProvider),
  );
  final extractionService = ref.watch(extractionServiceProvider);
  final deezerApi = ref.watch(deezerApiProvider);
  final downloadedTrackDao = ref.watch(downloadedTrackDaoProvider);
  final listeningHistoryDao = ref.watch(listeningHistoryDaoProvider);
  final playlistDao = ref.watch(playlistDaoProvider);
  final supabasePlaylistRepo = ref.watch(supabasePlaylistRepositoryProvider);
  final radioService = RadioService(deezerApi: deezerApi);

  final controller = SyncoraPlayerController(
    engine: engine,
    extractionService: extractionService,
    deezerApi: deezerApi,
    downloadedTrackDao: downloadedTrackDao,
    listeningHistoryDao: listeningHistoryDao,
    radioService: radioService,
    isConnectedGetter: () => ref.read(isConnectedProvider).value ?? true,
    radioEnabledGetter: () => ref.read(radioEnabledProvider),
    crossfadeDurationGetter: () => ref.read(crossfadeDurationProvider),
    engineEvents: ref.watch(engineManagerProvider)?.events,
    onUnplayable: (track, reason) => ref.read(unplayableTrackLogProvider).record(track, reason),
    onListenRecorded: () {
      // Sube la escucha apenas se graba: antes solo se subía en
      // `syncOnStartup()` o al refrescar Estadísticas, por eso lo escuchado en
      // el celular no aparecía en el PC hasta abrir Estadísticas en el celular.
      // En modo local no hay nada que subir.
      if (ref.read(localModeProvider)) return;
      ref.read(syncServiceProvider).pushListeningHistoryIfDue();
    },
  );

  controller.init();

  // Ronda 15: lo que hace el reproductor y el motor de extracción queda en el
  // registro de diagnóstico (en release no se veía en ningún lado).
  final diagSubs = [
    controller.onLogMessage.listen(DiagnosticLog.add),
    extractionService.onLogMessage.listen(DiagnosticLog.add),
  ];
  ref.onDispose(() {
    for (final s in diagSubs) {
      s.cancel();
    }
  });

  if (!kIsWeb && Platform.isWindows && !_isTestEnv) {
    try {
      final winControls = WindowsMediaControls(
        controller,
        playlistDao,
        supabasePlaylistRepo,
        deezerApi,
        () => ref.read(canEditProvider),
      );
      ref.onDispose(winControls.dispose);
    } catch (e) {
      debugPrint('WindowsMediaControls no disponible en este entorno: $e');
    }
  } else if (!kIsWeb && Platform.isAndroid) {
    try {
      _initAndroidAudioService(
        controller,
        playlistDao,
        supabasePlaylistRepo,
        deezerApi,
        () => ref.read(canEditProvider),
        downloadedTrackDao,
        ref.watch(savedAlbumDaoProvider),
        ref.watch(folderDaoProvider),
      );
    } catch (e) {
      debugPrint('AndroidAudioService no disponible en este entorno: $e');
    }
    // H-R3-1: foco de audio e interrupciones (alarma, llamada, historia de
    // Instagram, auriculares desconectados). Solo Android: en Windows no hay
    // un modelo de foco equivalente y `media_kit` convive con el resto del
    // sistema sin pedirlo.
    if (!_isTestEnv) {
      try {
        final focus = AudioFocusService(
          // `userInitiated: false` — esta pausa la pide el sistema, no el
          // usuario. Es lo que permite distinguir después si conviene
          // reanudar al acabar la interrupción.
          onPause: () => controller.pause(userInitiated: false),
          onResume: controller.play,
          isPlaying: () => controller.state.engine.playing,
          wasPausedByUser: () => controller.lastPauseWasUserInitiated,
        );
        // El `try/catch` de fuera solo atrapa fallos SÍNCRONOS; `attach()`
        // hace await sobre el plugin, así que sus errores llegarían como
        // error de Future no capturado y el fallo quedaría sin rastro.
        unawaited(focus.attach().catchError(
          (Object e) => debugPrint('AudioFocusService: fallo al conectar la sesión de audio: $e'),
        ));
        ref.onDispose(focus.dispose);
      } catch (e) {
        debugPrint('AudioFocusService no disponible en este entorno: $e');
      }
    }
  }

  return controller;
});

void _initAndroidAudioService(
  SyncoraPlayerController controller, [
  PlaylistDao? playlistDao,
  SupabasePlaylistRepository? supabaseRepo,
  DeezerApi? deezerApi,
  bool Function()? canEditGetter,
  DownloadedTrackDao? downloadedTrackDao,
  SavedAlbumDao? savedAlbumDao,
  FolderDao? folderDao,
]) {
  final currentHandler = _globalAndroidAudioHandler;
  if (currentHandler != null) {
    if (currentHandler is SyncoraAudioHandler) {
      currentHandler.updateController(
        controller,
        playlistDao: playlistDao,
        supabaseRepo: supabaseRepo,
        deezerApi: deezerApi,
        canEditGetter: canEditGetter,
        downloadedTrackDao: downloadedTrackDao,
        savedAlbumDao: savedAlbumDao,
        folderDao: folderDao,
      );
    }
    return;
  }
  AudioService.init(
    builder: () => SyncoraAudioHandler(
      controller,
      playlistDao: playlistDao,
      supabaseRepo: supabaseRepo,
      deezerApi: deezerApi,
      canEditGetter: canEditGetter,
      downloadedTrackDao: downloadedTrackDao,
      savedAlbumDao: savedAlbumDao,
      folderDao: folderDao,
    ),
    config: const AudioServiceConfig(
      // Ronda 5 (Android Auto): las carpetas como cuadrícula y las canciones
      // como lista. Ronda 13: botón de búsqueda (teclado con el auto
      // detenido, voz siempre). `audio_service` convierte el `true` a
      // booleano al armar el Bundle (`AudioServiceConfig.getBrowsableRootExtras`
      // prueba int, luego boolean); la ronda 5 lo había quitado sin haberlo
      // visto fallar.
      androidBrowsableRootExtras: {
        'android.media.browse.CONTENT_STYLE_BROWSABLE_HINT': 2,
        'android.media.browse.CONTENT_STYLE_PLAYABLE_HINT': 1,
        'android.media.browse.SEARCH_SUPPORTED': true,
      },
      androidNotificationChannelId: 'com.syncora.player',
      androidNotificationChannelName: 'Syncora Player',
      // `androidNotificationOngoing` pasa a `false` porque `audio_service`
      // tiene un assert que prohíbe combinarlo con
      // `androidStopForegroundOnPause: false`. Se pierde poco: mientras el
      // servicio siga en primer plano la notificación se mantiene igual, y en
      // Android 14+ el sistema deja descartar las notificaciones de servicios
      // en primer plano de todos modos.
      androidNotificationOngoing: false,
      // Ronda 3 bis: mantener el servicio en primer plano AUNQUE esté pausado.
      //
      // Con el default (`true`), al pausar se suelta el foreground service y
      // la app pasa a ser un proceso de fondo corriente — candidata a que
      // Android la mate en cuanto otra app pesada (Instagram, TikTok) pide
      // memoria. Eso encaja con "la app se cerró por completo tras usar
      // TikTok un par de minutos": el manejo de foco de audio que se añadió en
      // A1 ahora SÍ pausa cuando otra app toma el foco, así que expone este
      // camino mucho más que antes.
      androidStopForegroundOnPause: false,
      // Android exige que el icono chico de la notificacion sea monocromo
      // (solo alfa): con `mipmap/ic_launcher`, que es a color, el sistema lo
      // dibujaba como un cuadro blanco o directamente lo omitia. El proyecto ya
      // tiene la variante monocroma del logo generada para el launcher.
      androidNotificationIcon: 'drawable/ic_launcher_monochrome',
    ),
  ).then((handler) {
    _globalAndroidAudioHandler = handler;
    debugPrint('[AudioService] Servicio de audio listo (notificación y pantalla de bloqueo).');
    unawaited(_refreshAndroidAutoRoots());
    // Ronda 13: widgets de la pantalla de inicio. Desde aquí sus botones ya
    // pueden mandar teclas multimedia en vez de abrir la app.
    unawaited(SyncoraAndroid.playerReady());
    handler.widgetPublisher = NowPlayingWidgetPublisher(
      send: (s, coverPath) => SyncoraAndroid.updateNowPlaying(
        hasTrack: s.hasTrack,
        title: s.title,
        artist: s.artist,
        coverPath: coverPath,
        playing: s.playing,
      ),
      resolveCover: _widgetCoverPath,
    );
  }).catchError((Object e, StackTrace st) {
    // Sin servicio no hay notificación ni reproductor en la pantalla de
    // bloqueo; antes este fallo no dejaba ningún rastro.
    debugPrint('[AudioService] No se pudo iniciar el servicio de audio: $e. $st');
  });
}

/// Ronda 14: Android Auto en un coche real no mostraba nada.
///
/// En el coche la app suele estar cerrada: Android Auto despierta el servicio
/// de audio y pide la raíz de navegación enseguida. Dart tarda ~1.3 s en
/// registrar el handler (medido en el teléfono) y, mientras tanto,
/// `audio_service` contesta con una lista vacía; Android Auto se queda con
/// esa raíz vacía (sin pestañas) y no vuelve a preguntar. En el DHU la app ya
/// estaba abierta y no se veía. Avisar que la raíz cambió hace que la vuelva a
/// pedir, ya con el handler listo.
///
/// Va por la interfaz de plataforma porque `AudioService.notifyChildrenChanged`
/// manda `options` nulo y `MediaBrowserServiceCompat` lo rechaza.
Future<void> _refreshAndroidAutoRoots() async {
  for (final root in const [AudioService.browsableRootId, AudioService.recentRootId]) {
    try {
      await AudioServicePlatform.instance.notifyChildrenChanged(
        NotifyChildrenChangedRequest(parentMediaId: root, options: const {}),
      );
    } catch (e) {
      debugPrint('[AudioService] No se pudo avisar a Android Auto ($root): $e');
    }
  }
}

/// Archivo local de la portada para el widget. Las URLs salen de la misma
/// caché con la que `audio_service` pinta la notificación (no se baja dos
/// veces).
Future<String?> _widgetCoverPath(Uri art) async {
  if (art.scheme == 'file') return art.toFilePath();
  if (art.scheme != 'http' && art.scheme != 'https') return null;
  final file = await AudioService.cacheManager.getSingleFile(art.toString());
  return file.path;
}

/// Selector reactivo: ¿se está reproduciendo audio?
final isPlayingProvider = Provider<bool>((ref) =>
    ref.watch(syncoraPlayerControllerProvider).state.engine.playing);

/// Selector reactivo: pista actual en reproducción.
final currentTrackProvider = Provider<SyncoraTrack?>((ref) =>
    ref.watch(syncoraPlayerControllerProvider).state.currentTrack);

/// Selector reactivo: snapshot completo del estado del reproductor.
final playerStateProvider = Provider<SyncoraPlayerState>((ref) =>
    ref.watch(syncoraPlayerControllerProvider).state);

/// Selector reactivo: ids de pista marcadas "no disponible esta sesión"
/// (Fase 7.C.2, D-21). Deriva de `SyncoraPlayerState.unavailableTrackIds`,
/// que vive en memoria dentro del controlador — se resetea solo al
/// reiniciar la app (D-21 se cumple gratis, sin persistencia aparte).
final unavailableTrackIdsProvider = Provider<Set<String>>((ref) =>
    ref.watch(playerStateProvider).unavailableTrackIds);

/// StateProvider para controlar la apertura del panel de cola de reproducción en escritorio
final isQueueOpenProvider = StateProvider<bool>((ref) => false);

/// StateProvider para controlar la apertura de la vista central de letras en escritorio
final isLyricsOpenProvider = StateProvider<bool>((ref) => false);

