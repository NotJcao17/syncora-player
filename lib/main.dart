import 'dart:async';
import 'dart:io';
import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:smtc_windows/smtc_windows.dart';
import 'package:window_manager/window_manager.dart';
import 'package:background_downloader/background_downloader.dart';
import 'app.dart';
import 'core/cache/cover_cache_service.dart';
import 'core/diagnostics/diagnostic_log.dart';
import 'core/images/custom_image_service.dart';
import 'core/layout/edge_to_edge_keeper.dart';
import 'core/settings/app_settings_store.dart';
import 'core/storage/legacy_documents_migration.dart';
import 'core/theme/app_theme.dart';
import 'data/local_db/database_provider.dart';
import 'data/local_db/syncora_database.dart';
import 'features/auth/local_mode_provider.dart';
import 'features/auth/services/account_data_owner.dart';
import 'core/navigation/shared_playlist_links.dart';
import 'core/navigation/widget_links.dart';
import 'features/auth/services/auth_deep_link_errors.dart';
import 'features/auth/services/local_mode_storage.dart';
import 'features/player/session/player_session_storage.dart';
import 'features/search/search_history_storage.dart';

Future<void> _handleAuthDeepLink(Uri rawUri) async {
  final rawString = rawUri.toString().trim();
  debugPrint('🔗 Deep Link recibido: $rawString');

  Uri targetUri = rawUri;
  if (rawString.contains('syncoraplayer://')) {
    final idx = rawString.indexOf('syncoraplayer://');
    final cleanUrl = rawString.substring(idx);
    final parsed = Uri.tryParse(cleanUrl);
    if (parsed != null) {
      targetUri = parsed;
    }
  }

  // Ronda 13: toque en un widget de la pantalla de inicio.
  final widgetRoute = widgetRouteFromUri(targetUri);
  if (widgetRoute != null) {
    pendingWidgetRoute.value = widgetRoute;
    return;
  }

  // Playlist compartida desde la web: no es un callback de OAuth.
  final sharedPlaylistId = sharedPlaylistIdFromUri(targetUri);
  if (sharedPlaylistId != null) {
    pendingSharedPlaylist.value = sharedPlaylistId;
    return;
  }

  // Fase 7.H.5 (hallazgo de la revisión independiente): si el callback de
  // OAuth trae un error (`error`/`error_description`, en query o fragment
  // según el flujo), no hay sesión que extraer -- avisar por
  // `authDeepLinkErrors` en vez de caer en el camino de abajo, que solo
  // sabe buscar tokens/código y se queda en silencio si no encuentra
  // ninguno. Cubre, entre otros, el rechazo del hook "Before User Created"
  // por cupo de cuentas lleno (7.H.2) en Android/iOS.
  final fragmentParams =
      targetUri.fragment.isNotEmpty ? Uri.splitQueryString(targetUri.fragment) : const <String, String>{};
  final errorCode = targetUri.queryParameters['error'] ?? fragmentParams['error'];
  final errorDescription = targetUri.queryParameters['error_description'] ?? fragmentParams['error_description'];
  if (errorCode != null && errorCode.isNotEmpty) {
    debugPrint('⚠️ Deep link de OAuth con error: $errorCode ($errorDescription)');
    authDeepLinkErrors.add(errorDescription ?? errorCode);
    return;
  }

  try {
    await Supabase.instance.client.auth.getSessionFromUrl(targetUri);
    debugPrint('✅ getSessionFromUrl completado');
  } catch (e) {
    debugPrint('⚠️ getSessionFromUrl error: $e');
  }

  // Fallback: si el cliente aún no inició sesión, intentar extraer tokens o código
  final currentSession = Supabase.instance.client.auth.currentSession;
  if (currentSession == null) {
    final fragment = targetUri.fragment;
    final query = targetUri.queryParameters;

    String? accessToken = query['access_token'];
    String? refreshToken = query['refresh_token'];
    String? code = query['code'];

    if ((accessToken == null || accessToken.isEmpty) && fragment.isNotEmpty) {
      final params = Uri.splitQueryString(fragment);
      accessToken = params['access_token'];
      refreshToken = params['refresh_token'];
      code ??= params['code'];
    }

    if (code != null && code.isNotEmpty) {
      try {
        await Supabase.instance.client.auth.exchangeCodeForSession(code);
        debugPrint('✅ exchangeCodeForSession manual exitoso');
      } catch (ex) {
        debugPrint('⚠️ exchangeCodeForSession manual falló: $ex');
      }
    } else if (refreshToken != null && refreshToken.isNotEmpty) {
      try {
        await Supabase.instance.client.auth.setSession(refreshToken);
        debugPrint('✅ setSession manual exitoso');
      } catch (ex) {
        debugPrint('⚠️ setSession manual falló: $ex');
      }
    }
  }
}

/// Devuelve la base que tuvo que abrir para borrar, para que la app reuse esa
/// misma instancia en vez de abrir una segunda sobre el mismo archivo.
///
/// [interruptedLocalMigration]: la app se cerró a mitad de subir el modo
/// local a una cuenta nueva (ver la autocorrección de más abajo). Lo que
/// quedó en el dispositivo es de esa cuenta aunque el dueño anotado siga
/// siendo el modo local: se adopta sin borrar, como antes de este cambio.
Future<SyncoraDatabase?> _reconcileLocalDataOwner(
  AppSettingsStore settings, {
  required LocalModeStorage localModeStorage,
  required bool isLocalMode,
  required bool interruptedLocalMigration,
}) async {
  SyncoraDatabase? database;
  try {
    final userId = Supabase.instance.client.auth.currentUser?.id;
    final current = userId ?? (isLocalMode ? localModeDataOwner : null);
    if (current == null) return null;

    final stored = settings.getString(localDataOwnerKey);
    final wipe = shouldWipeLocalData(storedOwner: stored, newOwner: current) &&
        !(interruptedLocalMigration && stored == localModeDataOwner);
    if (wipe) {
      database = SyncoraDatabase();
      await wipeAccountDataAtRest(
        db: database,
        images: CustomImageService(),
        localModeStorage: localModeStorage,
        searchHistory: SecureSearchHistoryStorage(),
        clearPlayerSession: () => PlayerSessionStorage().clear(),
      );
    }
    if (stored != current) await settings.setString(localDataOwnerKey, current);
  } catch (_) {
    // Best-effort: si el borrado falla a medias, el dueño no cambia y se
    // reintenta en el próximo arranque.
  }
  return database;
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Ronda 15: registro de diagnóstico del reproductor (no bloquea el arranque).
  unawaited(DiagnosticLog.init());

  // Edge-to-edge transparent status bar y navigation bar en Android y tema oscuro
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
      // Igual que la barra de navegacion de la app (`AppTheme.surface`) y no el
      // fondo: abajo siempre hay nav bar o mini reproductor, asi que dejarlo
      // transparente mostraba el fondo mas oscuro y se leia como una franja.
      systemNavigationBarColor: AppTheme.surface,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );
  // Ronda 16: la ventana puede recrearse con el motor de Flutter vivo
  // (audio_service) y perder el edge-to-edge (franja negra abajo).
  if (!kIsWeb && Platform.isAndroid) {
    WidgetsBinding.instance.addObserver(EdgeToEdgeKeeper());
  }

  // Configurar background_downloader (Doze Mode / WorkManager en Android)
  if (!kIsWeb) {
    try {
      await FileDownloader().configure(
        globalConfig: [(Config.requestTimeout, const Duration(seconds: 60))],
        androidConfig: [(Config.holdingQueue, null)],
      );
    } catch (_) {}
  }

  // Cargar variables de entorno
  try {
    await dotenv.load(fileName: ".env");
  } catch (_) {}

  // Init sqflite_common_ffi en Windows
  if (!kIsWeb && Platform.isWindows) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  // Init Supabase
  final rawUrl = dotenv.env['SUPABASE_URL'] ?? '';
  final rawKey = dotenv.env['SUPABASE_ANON_KEY'] ?? '';

  final validUrl = (rawUrl.isNotEmpty &&
          rawUrl != 'tu_url_aqui' &&
          (rawUrl.startsWith('http://') || rawUrl.startsWith('https://')))
      ? rawUrl
      : 'https://placeholder.supabase.co';

  final validKey = (rawKey.isNotEmpty && rawKey != 'tu_anon_key_aqui')
      ? rawKey
      : 'placeholder-anon-key';

  await Supabase.initialize(
    url: validUrl,
    publishableKey: validKey,
    authOptions: const FlutterAuthClientOptions(
      authFlowType: AuthFlowType.pkce,
    ),
  );

  // AppLinks listener para Deep Links / OAuth redirect callbacks
  final appLinks = AppLinks();
  try {
    final initialUri = await appLinks.getInitialLink();
    if (initialUri != null) {
      await _handleAuthDeepLink(initialUri);
    }
  } catch (_) {}

  appLinks.uriLinkStream.listen((uri) async {
    await _handleAuthDeepLink(uri);
  });

  // MediaKit, SMTCWindows y WindowManager solo se inicializan en Windows
  if (!kIsWeb && Platform.isWindows) {
    MediaKit.ensureInitialized();
    await windowManager.ensureInitialized();

    // SMTC debe quedar inicializado (y esperado) ANTES de `runApp()`: los
    // controles de hover de la barra de tareas nunca aparecían porque esta
    // llamada vivía sin `await` dentro del callback de
    // `waitUntilReadyToShow` -- una carrera con `runApp()` de más abajo, que
    // sigue de largo sin esperar a que ese callback termine. El primer
    // provider que lee `syncoraPlayerControllerProvider` (ya durante el
    // primer build) construye `WindowsMediaControls`, que a su vez crea el
    // `SMTCWindows` real -- si `RustLib.init()` (dentro de
    // `SMTCWindows.initialize()`) todavía no había corrido en ese momento,
    // esa construcción lanzaba una excepción atrapada en silencio por su
    // propio try/catch, y SMTC quedaba sin registrar para toda la sesión.
    await SMTCWindows.initialize();

    const windowOptions = WindowOptions(
      size: Size(1280, 720),
      minimumSize: Size(900, 600),
      center: true,
      backgroundColor: Colors.transparent,
      skipTaskbar: false,
      titleBarStyle: TitleBarStyle.hidden,
    );

    windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.show();
      await windowManager.focus();
    });
  }

  // Windows: los datos vivían en Documentos; se mudan a la carpeta de la app
  // antes de que nada abra la base o lea una portada (ver app_storage.dart).
  await migrateWindowsDataOutOfDocuments();

  // Resuelve el directorio de portadas una sola vez para que la UI pueda
  // preguntar de forma síncrona si una pista descargada ya tiene portada en
  // disco (ver `CoverCacheService.localCoverFileSync`), y así mostrarla sin
  // conexión.
  try {
    await CoverCacheService().warmUp();
  } catch (_) {}

  // Fase 7.I.1: precargar el modo local ANTES de `runApp` -- `localModeProvider`
  // se lee de forma síncrona en el `redirect` de `app_router.dart` (GoRouter
  // no permite un redirect asíncrono ahí), así que el valor persistido tiene
  // que estar listo desde el primer frame, no cargarse después vía
  // `FutureProvider`.
  final localModeStorage = SecureLocalModeStorage();
  bool initialLocalMode = false;
  try {
    initialLocalMode = await localModeStorage.getIsLocalMode();
  } catch (_) {}
  bool interruptedLocalMigration = false;

  // Hallazgo de la revisión independiente de 7.I: si la app se cerró (o
  // crasheó) a mitad de `_migrateLocalLibrary` (`auth_screen.dart`), el
  // `finally` que limpia el flag de modo local nunca llegó a correr -- el
  // flag persistido queda en `true` con una sesión real ya establecida
  // (Supabase también persiste su sesión en disco, independiente de esto).
  // Sin este chequeo, `computeAuthRedirect` no rebota a nadie (`hasUser`
  // manda), pero el resto de la UI (Configuración, `library_screen.dart`,
  // `app_shell.dart`) queda mostrando el estado "modo local" para un
  // usuario que en realidad ya tiene cuenta -- sin "Cerrar sesión" visible
  // y sin forma de llegar a `/auth` (`computeAuthRedirect` rebota `/auth`
  // a `/` porque `hasUser == true`). Se autocorrige acá: si ya hay sesión
  // real, el flag persistido es obsoleto, se descarta antes de inyectarlo.
  // (Las playlists locales que hubieran quedado a mitad de subir no se
  // pierden -- quedan como playlists local-only normales, ya un estado
  // soportado, ver H-5 -- pero no se reintenta su migración automáticamente
  // tras este punto.)
  if (initialLocalMode) {
    try {
      if (Supabase.instance.client.auth.currentUser != null) {
        initialLocalMode = false;
        interruptedLocalMigration = true;
        await localModeStorage.setLocalMode(false);
      }
    } catch (_) {}
  }

  // Ajustes de Configuración: cargados antes de `runApp` para que el
  // reproductor nunca arranque con los valores por defecto.
  AppSettingsStore settingsStore;
  try {
    settingsStore = await AppSettingsStore.load();
  } catch (_) {
    settingsStore = AppSettingsStore.inMemory();
  }

  // Cambio de cuenta que no pasó por la pantalla de inicio de sesión (p. ej.
  // un login con Google en Android que abre la app en frío por deep link):
  // si los datos locales son de otra cuenta, se borran aquí, antes de que
  // Inicio, el reproductor o el sync lleguen a leerlos. Ver
  // `account_data_owner.dart`.
  final database = await _reconcileLocalDataOwner(
    settingsStore,
    localModeStorage: localModeStorage,
    isLocalMode: initialLocalMode,
    interruptedLocalMigration: interruptedLocalMigration,
  );

  runApp(
    ProviderScope(
      overrides: [
        if (database != null)
          syncoraDatabaseProvider.overrideWith((ref) {
            ref.onDispose(database.close);
            return database;
          }),
        appSettingsStoreProvider.overrideWithValue(settingsStore),
        localModeStorageProvider.overrideWithValue(localModeStorage),
        localModeProvider.overrideWith(() => LocalModeNotifier(initialLocalMode)),
      ],
      child: const SyncoraApp(),
    ),
  );
}
