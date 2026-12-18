import 'dart:async';
import 'dart:developer' as dev;

import 'package:flutter/widgets.dart';

import '../../core/extraction/engine/engine_manager.dart' show EngineEvent;
import '../../core/extraction/extraction_service.dart';
import '../../core/extraction/models/extraction_request.dart';
import '../../core/extraction/models/extraction_result.dart';
import '../../core/extraction/retry_policy.dart';
import '../../core/extraction/youtube_session_refresher.dart';
import '../../data/apis/deezer_api.dart';
import '../../data/local_db/daos/downloaded_track_dao.dart';
import '../../data/local_db/daos/listening_history_dao.dart';
import '../../data/local_db/syncora_database.dart' show DownloadedTrack;
import '../../data/models/deezer/deezer_track.dart';

import 'audio_engine/audio_engine_state.dart';
import 'listen_tracking.dart';
import 'player_models.dart';
import 'radio/radio_service.dart';
import 'session/player_session_storage.dart';

/// Snapshot inmutable del estado completo del reproductor (cola dual +
/// reproducción).
///
/// Modelo de cola dual (Fase 7.A, ver `docs/plan_fase_7.md` D-1/D-2/D-3):
/// - [manualQueue]: lo que el usuario agregó explícitamente ("reproducir a
///   continuación" / "agregar a la cola"). FIFO, sobrevive a cambios de
///   shuffle/playlist, nunca la tocan las funciones de IA.
/// - [autoQueue]: regenerable, viene del contexto activo
///   (playlist/álbum/etc. — ver [originalContextTracks]).
/// - En cada avance, la manual se prioriza sobre la automática (D-1).
/// - [history]: pila única de reproducción (sin importar de qué cola vino
///   la pista) para "anterior" (D-3), acotada a 50 entradas.
@immutable
class SyncoraPlayerState {
  /// Pista activa (null si no suena nada). Ya no se deriva de un índice
  /// sobre una lista plana — es un campo propio.
  final SyncoraTrack? currentTrack;

  /// De qué cola provino [currentTrack] (null si no suena nada).
  final QueueOrigin? currentOrigin;

  /// Cola manual, FIFO (D-2).
  final List<SyncoraTrack> manualQueue;

  /// Cola automática, regenerable desde [originalContextTracks].
  final List<SyncoraTrack> autoQueue;

  /// Snapshot inmutable del contexto activo completo (la playlist/álbum tal
  /// como se pasó a [setQueue]), usado para regenerar [autoQueue] al
  /// togglear shuffle o al hacer loop con repeat-all.
  final List<SyncoraTrack> originalContextTracks;

  /// Pila de historial de reproducción único (D-3): más reciente al final,
  /// acotada a 50 entradas (se descarta la más antigua al superar el cupo).
  final List<HistoryEntry> history;

  final AudioEngineState engine;
  final SyncoraRepeatMode repeatMode;
  final bool shuffle;
  final bool skipSilence;
  final String? activeContextId;

  bool get isShuffle => shuffle;

  /// Último error de extracción relevante (403 / red / not found). Lo usa la UI
  /// para mostrar un mensaje (Pitfalls #11 y #14: pausa inmediata, no bucle).
  final ExtractionError? lastError;
  final String? lastErrorMessage;

  /// Ids de pista marcadas "no disponible esta sesión" tras un fallo lógico
  /// de extracción (Fase 7.C.2, D-21). **Solo de sesión, nunca persistido**:
  /// vive en memoria dentro de este estado, así que se resetea solo al
  /// reiniciar el controlador (la app) — nunca se escribe en
  /// `PlayerSessionData`/`PlayerSessionStorage` a propósito.
  final Set<String> unavailableTrackIds;

  /// Último aviso puntual del reproductor para la UI (Fase 7.C + H-6). A
  /// diferencia de [lastError]/[lastErrorMessage] (que se limpian al
  /// avanzar con éxito, ver `_advance()`), este campo NUNCA se limpia solo
  /// — es un registro de "último evento", y la UI lo consume comparando
  /// [PlayerNotice.id] contra el de la emisión anterior (ver `app_shell.dart`).
  final PlayerNotice? notice;

  /// Ronda 5 (H-R5-3): el controlador está arrancando una pista (búsqueda,
  /// match y extracción incluidos). En esa ventana el motor está parado
  /// (`idle`), así que sin este campo la UI mostraba "play" durante los
  /// segundos más largos de la carga.
  final bool isPreparing;

  /// ¿Hay que mostrar el indicador de carga? Cubre la preparación previa al
  /// motor y la carga/bufferizado del propio motor.
  bool get isLoading =>
      isPreparing ||
      engine.processingState == AudioProcessingState.loading ||
      engine.processingState == AudioProcessingState.buffering;

  /// La pista que sonaría al avanzar (la manual tiene prioridad, D-2).
  SyncoraTrack? get upNext => manualQueue.isNotEmpty
      ? manualQueue.first
      : (autoQueue.isNotEmpty ? autoQueue.first : null);

  const SyncoraPlayerState({
    this.currentTrack,
    this.currentOrigin,
    this.manualQueue = const [],
    this.autoQueue = const [],
    this.originalContextTracks = const [],
    this.history = const [],
    this.engine = AudioEngineState.initial,
    this.repeatMode = SyncoraRepeatMode.off,
    this.shuffle = false,
    this.skipSilence = false,
    this.activeContextId,
    this.lastError,
    this.lastErrorMessage,
    this.unavailableTrackIds = const {},
    this.notice,
    this.isPreparing = false,
  });

  static const SyncoraPlayerState initial = SyncoraPlayerState();

  SyncoraPlayerState copyWith({
    SyncoraTrack? currentTrack,
    bool clearCurrentTrack = false,
    QueueOrigin? currentOrigin,
    bool clearCurrentOrigin = false,
    List<SyncoraTrack>? manualQueue,
    List<SyncoraTrack>? autoQueue,
    List<SyncoraTrack>? originalContextTracks,
    List<HistoryEntry>? history,
    AudioEngineState? engine,
    SyncoraRepeatMode? repeatMode,
    bool? shuffle,
    bool? skipSilence,
    String? activeContextId,
    bool clearContext = false,
    ExtractionError? lastError,
    String? lastErrorMessage,
    bool clearError = false,
    Set<String>? unavailableTrackIds,
    PlayerNotice? notice,
    bool? isPreparing,
  }) {
    return SyncoraPlayerState(
      currentTrack: clearCurrentTrack ? null : (currentTrack ?? this.currentTrack),
      currentOrigin: clearCurrentOrigin ? null : (currentOrigin ?? this.currentOrigin),
      manualQueue: manualQueue ?? this.manualQueue,
      autoQueue: autoQueue ?? this.autoQueue,
      originalContextTracks: originalContextTracks ?? this.originalContextTracks,
      history: history ?? this.history,
      engine: engine ?? this.engine,
      repeatMode: repeatMode ?? this.repeatMode,
      shuffle: shuffle ?? this.shuffle,
      skipSilence: skipSilence ?? this.skipSilence,
      activeContextId: clearContext ? null : (activeContextId ?? this.activeContextId),
      lastError: clearError ? null : (lastError ?? this.lastError),
      lastErrorMessage:
          clearError ? null : (lastErrorMessage ?? this.lastErrorMessage),
      unavailableTrackIds: unavailableTrackIds ?? this.unavailableTrackIds,
      notice: notice ?? this.notice,
      isPreparing: isPreparing ?? this.isPreparing,
    );
  }
}

/// Única fuente de la verdad del estado de reproducción (Pitfall #12:
/// `audio_service` v0.18+ corre en el Main Isolate, así que este controlador
/// puede compartir estado con la UI directamente).
///
/// Orquesta:
/// - [AudioEngine] (just_audio/media_kit): reproducción nativa.
/// - [ExtractionService]: resolución de URLs firmadas de YouTube.
/// - [RetryPolicy]: guard anti-bucle 403 (máx. 1 reintento).
/// - [PlayerSessionStorage]: persistencia de estado de reproducción y cola.

class SyncoraPlayerController extends ChangeNotifier {
  SyncoraPlayerController({
    required AudioEngine engine,
    required ExtractionService extractionService,
    DeezerApi? deezerApi,
    DownloadedTrackDao? downloadedTrackDao,
    ListeningHistoryDao? listeningHistoryDao,
    RadioService? radioService,
    bool Function()? isConnectedGetter,
    bool Function()? radioEnabledGetter,
    Duration Function()? crossfadeDurationGetter,
    VoidCallback? onListenRecorded,
    // Ronda 10: canción que no se pudo reproducir (Configuración la muestra).
    void Function(SyncoraTrack track, String reason)? onUnplayable,
    // Inyectable solo para tests (ver `syncora_player_controller_test.dart`,
    // grupo "Fase 7.F.2" -- un doble que devuelve una sesión restaurada con
    // `currentTrack: null` y `manualQueue` no vacía, el único camino
    // alcanzable en la app real hacia ese estado, del que dependen las
    // pruebas de regresión de D-1 sobre `interleaveIntoAutoQueue`).
    PlayerSessionStorage? sessionStorage,
    // Solo para tests: acorta el techo de espera de carga del motor
    // ([_engineLoadTimeout]) para no tener que esperar 30 s reales.
    Duration? engineLoadTimeout,
    // Fase 8.A: avisos del motor de extracción (recuperado / sin arreglo).
    // `null` en tests y web, donde no hay motor real.
    Stream<EngineEvent>? engineEvents,
  })  : _engineEvents = engineEvents, // ignore: prefer_initializing_formals
        _engineLoadTimeout = engineLoadTimeout ?? defaultEngineLoadTimeout,
        _engine = engine, // ignore: prefer_initializing_formals
        _extractionService = extractionService, // ignore: prefer_initializing_formals
        _deezerApi = deezerApi, // ignore: prefer_initializing_formals
        _downloadedTrackDao = downloadedTrackDao, // ignore: prefer_initializing_formals
        _listeningHistoryDao = listeningHistoryDao, // ignore: prefer_initializing_formals
        _radioService = radioService, // ignore: prefer_initializing_formals
        _isConnectedGetter = isConnectedGetter, // ignore: prefer_initializing_formals
        _radioEnabledGetter = radioEnabledGetter, // ignore: prefer_initializing_formals
        _crossfadeDurationGetter = crossfadeDurationGetter, // ignore: prefer_initializing_formals
        _onListenRecorded = onListenRecorded, // ignore: prefer_initializing_formals
        _onUnplayable = onUnplayable, // ignore: prefer_initializing_formals
        _sessionStorage = sessionStorage ?? PlayerSessionStorage();

  final AudioEngine _engine;
  final ExtractionService _extractionService;
  final Stream<EngineEvent>? _engineEvents;
  StreamSubscription<EngineEvent>? _engineEventSub;

  /// Pista que quedó en pausa porque el motor de extracción se rompió (Fase
  /// 8.A). Cuando el `EngineManager` avisa que otro motor funciona, se
  /// reintenta sola — siempre que siga siendo la pista actual.
  String? _awaitingEngineRecoveryTrackId;
  final DeezerApi? _deezerApi;
  final DownloadedTrackDao? _downloadedTrackDao;
  final ListeningHistoryDao? _listeningHistoryDao;
  final RadioService? _radioService;
  final bool Function()? _isConnectedGetter;
  final bool Function()? _radioEnabledGetter;

  /// Duración configurada de crossfade (Fase 7.D.5, Configuración:
  /// off/2s/4s/6s). `null` o `Duration.zero` == "off" — mismo default
  /// conservador que `crossfadeDurationProvider`.
  final Duration Function()? _crossfadeDurationGetter;

  /// Se dispara al registrar una escucha, para subirla a la nube en el momento
  /// (ver `player_providers.dart`).
  final VoidCallback? _onListenRecorded;

  /// Se dispara cada vez que una canción no se pudo reproducir (ronda 10),
  /// para el registro de Configuración (`UnplayableTrackLog`).
  final void Function(SyncoraTrack track, String reason)? _onUnplayable;

  void _recordUnplayable(SyncoraTrack track, String reason) {
    _log('[Play] No se pudo reproducir "${track.title}": $reason');
    _onUnplayable?.call(track, reason);
  }

  /// ¿La pista que está sonando AHORA MISMO se cargó desde descarga local
  /// (en vez de streaming)? Se actualiza justo después de arrancar
  /// reproducción con éxito desde cada camino en `_playCurrentInternal`, y
  /// se lee al llegar de nuevo a ese método para la pista SIGUIENTE, ANTES
  /// de sobreescribirlo — es la condición 3 del crossfade (Fase 7.D):
  /// nunca crossfade desde/hacia streaming (Pitfall #17).
  bool _currentPlaybackIsLocal = false;

  /// Id de la pista para la que ya se intentó (con éxito o no) el
  /// crossfade PREVENTIVO (Fase 7.D, rediseño) — evita reevaluar/disparar
  /// de nuevo en cada tick de posición mientras el tiempo restante siga
  /// bajo el umbral configurado. Comparar contra `_state.currentTrack?.id`
  /// en cada chequeo equivale a "resetear" el flag en todo punto que
  /// cambia `currentTrack` (setQueue/_advance/_retreat/playFromQueue/
  /// restauración de sesión/el propio crossfade preventivo) sin tener que
  /// acordarse de tocar cada uno de esos sitios por separado.
  String? _crossfadeAttemptedForTrackId;

  /// Guard SINCRÓNICO de "hay un crossfade en curso" (bug real reportado en
  /// pruebas manuales post-Fase 7: con crossfade activado, al terminar una
  /// canción el reproductor saltaba ~6 pistas de golpe).
  ///
  /// `_crossfadeAttemptedForTrackId` NO alcanzaba: compara contra
  /// `_state.currentTrack?.id`, pero `_runProactiveCrossfade` llama a
  /// `_commitAdvanceTo(next)` ANTES de `crossfadeToLocalSource(...)`, y ese
  /// método todavía tarda varios `await` (cargar y arrancar el motor
  /// entrante) en hacer el swap interno de cuál motor es el activo. Durante
  /// esa ventana — y después, durante todo el ramp de volumen — los ticks de
  /// posición seguían llegando del motor SALIENTE, con su posición ya a
  /// pocos segundos del EOF, mientras `currentTrack` ya era la pista
  /// siguiente: la comparación por id daba "todavía no se intentó" y
  /// disparaba OTRO crossfade preventivo, que avanzaba la cola otra vez, y
  /// así un avance por tick hasta que la cola se quedaba sin pistas
  /// descargadas. Como el wrapper solo tiene DOS motores, esa cascada además
  /// reusaba como motor "entrante" el mismo motor que estaba sonando, lo que
  /// explica el corte abrupto y el "suena un pedazo de la anterior y después
  /// la nueva" en vez de un fundido cruzado real.
  bool _isCrossfading = false;

  /// Generación del crossfade dueño de [_isCrossfading]: la liberación
  /// diferida del guard (programada para cuando el ramp de volumen del motor
  /// debería haber terminado) solo aplica si sigue siendo la vigente — así
  /// una transición nueva (skip manual, error, otra pista) nunca queda con
  /// el guard liberado por el temporizador de una transición anterior.
  int _crossfadeGeneration = 0;

  /// Margen sobre la duración del fade antes de liberar [_isCrossfading]:
  /// el ramp del motor avanza en pasos de 50ms y cada paso espera al motor
  /// nativo, así que termina siempre un poco después de la duración nominal.
  static const Duration _crossfadeSettleMargin = Duration(milliseconds: 400);

  final RetryPolicy _retryPolicy = RetryPolicy();
  final PlayerSessionStorage _sessionStorage;

  /// Cupo máximo de la pila de historial (D-3).
  static const int _historyCap = 50;

  /// Umbral de disparo de radio/cola infinita (Fase 7.B, D-10): cuando
  /// `autoQueue` baja a esta cantidad de pistas o menos, se genera un lote
  /// nuevo en segundo plano.
  ///
  /// Ronda 3 (B3), verificado al revisar el requisito "la cola infinita solo
  /// debe entrar cuando se acaba la playlist": **este umbral ya lo cumple, y
  /// no hace falta contar aparte las pistas del contexto.** El lote de radio
  /// siempre se anexa al FINAL de `autoQueue` (ver [_fetchRadioBatch]), así
  /// que generarlo con 5 pistas de playlist por delante no adelanta nada: se
  /// escuchan esas 5 y recién entonces empieza la radio. Lo que hacía que la
  /// radio pareciera entrar antes de tiempo era H-R3-3 — la cola en aleatorio
  /// se creaba recortada, así que el umbral se cruzaba a la cuarta canción de
  /// una playlist de 60. Corregido eso (ver [setQueue]), el disparo cae donde
  /// corresponde. Un contador extra de "pistas del contexto restantes" sería
  /// además redundante por construcción: nunca puede superar a
  /// `autoQueue.length`, así que jamás llegaría a decidir nada.
  static const int _radioTriggerThreshold = 5;

  /// Evita disparar fetches de radio concurrentes (Fase 7.B).
  bool _isFetchingRadio = false;

  /// Generación del fetch de radio dueño de [_isFetchingRadio] (ronda 3 bis).
  ///
  /// Sin esto, "Regenerar cola" estando ya en las canciones de radio no hacía
  /// nada: si había un lote en vuelo, `_maybeFetchRadio()` salía por el guard
  /// de concurrencia, y el lote viejo se descartaba después por el cambio de
  /// `_contextGeneration`. Resultado: cola vacía y ni una sugerencia nueva.
  /// Ahora el disparo forzado ignora ese guard, y el `finally` del lote viejo
  /// solo libera la bandera si sigue siendo el dueño.
  int _radioFetchGeneration = 0;

  /// Ids que la radio ya ofreció en esta sesión (ronda 3 bis).
  ///
  /// Sin esta memoria, pulsar "Regenerar cola" dos veces seguidas devolvía
  /// **exactamente el mismo lote**: el conjunto de exclusión se arma con lo
  /// que hay en las colas, y regenerar las vacía justo antes de pedir, así que
  /// las sugerencias recién descartadas volvían a estar disponibles. Encima
  /// `DeezerApi` cachea `/artist/{id}/radio`, de modo que las mismas semillas
  /// devuelven la misma lista. Resultado: la primera vez parecía funcionar y
  /// la segunda no hacía nada visible.
  ///
  /// Acotado a [_radioSuggestionMemoryCap] por FIFO para que no crezca sin
  /// límite en una sesión larga, y se ignora por completo si con él el lote
  /// sale vacío (ver [_fetchRadioBatch]): es una preferencia de variedad, no
  /// una regla que pueda dejar la cola sin nada.
  final List<String> _recentRadioSuggestions = [];
  static const int _radioSuggestionMemoryCap = 400;

  void _rememberRadioSuggestions(Iterable<String> ids) {
    _recentRadioSuggestions.addAll(ids);
    final excess = _recentRadioSuggestions.length - _radioSuggestionMemoryCap;
    if (excess > 0) _recentRadioSuggestions.removeRange(0, excess);
  }

  /// Saltos automáticos desde la última vez que algo sonó de verdad (ronda
  /// 10). Reemplaza al umbral de 3 fallos seguidos de 7.C.3: nunca hay dos
  /// saltos automáticos seguidos, el segundo fallo pausa (pedido del
  /// usuario). Cuenta cualquier salto automático (sin coincidencia, fallo de
  /// carga, error del motor al empezar) y solo se repone con reproducción
  /// real ([_noteRealPlayback]) o con una acción del usuario
  /// ([_resetAutoSkipBudget]), nunca con una extracción exitosa: una URL que
  /// el motor no puede abrir también se "extrae bien", y así se saltaba en
  /// bucle (Pitfall #14).
  int _autoSkipsWithoutPlayback = 0;

  /// Pista que ya se recargó una vez tras cortarse a mitad de canción.
  String? _engineRetryTrackId;

  /// Posición del motor al empezar a sonar sin interrupción (para medir
  /// reproducción real).
  Duration? _playbackRunStart;

  /// Lo que hace falta que suene para que cuente como reproducción real.
  static const Duration _realPlaybackMinimum = Duration(seconds: 3);

  /// Un error del motor pasado este punto es un corte a mitad de canción.
  static const Duration _midSongErrorThreshold = Duration(seconds: 5);

  void _resetAutoSkipBudget() {
    _autoSkipsWithoutPlayback = 0;
    _engineRetryTrackId = null;
  }

  void _noteRealPlayback(AudioEngineState engineState) {
    if (!engineState.playing || engineState.processingState != AudioProcessingState.ready) {
      _playbackRunStart = null;
      return;
    }
    final start = _playbackRunStart ??= engineState.position;
    if (engineState.position - start >= _realPlaybackMinimum &&
        (_autoSkipsWithoutPlayback != 0 || _engineRetryTrackId != null)) {
      _resetAutoSkipBudget();
    }
  }

  /// Pistas marcadas "no disponibles" durante la racha actual de fallos
  /// lógicos. Si la racha resulta ser un motor roto (Fase 8.A), se les quita
  /// la marca: no era culpa de ellas.
  final List<String> _logicalFailureStreakTrackIds = [];

  void _resetLogicalFailureStreak() {
    _logicalFailureStreakTrackIds.clear();
  }

  /// Punto único de "reproducción lograda" (7.C.3, revisión de código: bug
  /// real corregido). `_playCurrentInternal` tiene DOS caminos de éxito —
  /// extracción online (`ExtractionSuccess`) y descarga local (que retorna
  /// antes de llegar siquiera al bloque de extracción) — y ambos rompen por
  /// igual una racha de fallos lógicos. Antes el reset solo vivía en el
  /// branch de `ExtractionSuccess`: una descarga local reproducida con
  /// éxito ENTRE dos fallos lógicos no lo rompía, así que el guard de
  /// cascada podía dispararse con fallos separados por una reproducción
  /// real (ej. cola `[bad1, bad2, descargada, bad3]` disparaba el guard en
  /// bad3 con solo 3 fallos, ninguno consecutivo de verdad). Factorizado
  /// para que ambos caminos de éxito llamen al mismo punto.
  void _onPlaybackStartedSuccessfully() {
    _resetLogicalFailureStreak();
  }

  /// Contador monotónico de [PlayerNotice] (Fase 7.C + H-6): cada aviso
  /// nuevo que el controlador expone a la UI recibe un id distinto, para que
  /// la UI pueda distinguir "evento nuevo" de "el mismo estado, solo un
  /// rebuild" (ver docstring de `SyncoraPlayerState.notice`).
  int _noticeCounter = 0;

  PlayerNotice _nextNotice({
    required PlayerNoticeKind kind,
    required String message,
    String? trackTitle,
  }) {
    return PlayerNotice(
      id: ++_noticeCounter,
      kind: kind,
      message: message,
      trackTitle: trackTitle,
    );
  }

  /// Aviso de "esta acción necesita internet", emitido por los adaptadores
  /// del SO (pantalla de bloqueo de Android, botones del hover de la barra de
  /// tareas de Windows). Esos controles no tienen UI que apagar, así que en
  /// vez de deshabilitar un botón no ejecutan la acción y avisan por el mismo
  /// canal de [PlayerNotice] que ya consume `app_shell.dart`.
  void notifyActionBlockedOffline(String message) {
    _state = _state.copyWith(
      notice: _nextNotice(
        kind: PlayerNoticeKind.blockedOffline,
        message: message,
      ),
    );
    notifyListeners();
  }

  /// Contador monotónico de "sesión de contexto" (Fase 7.B, revisión: bug
  /// #1). Se incrementa en CADA llamada a [setQueue] (con o sin
  /// `activeContextId` — la mayoría de los call sites de la app, búsqueda/
  /// inicio/artista/track_tile, no pasan ninguno, así que comparar
  /// `activeContextId` no detectaba nada en el caso común: `null != null`
  /// siempre es falso). NO se incrementa en `_advance()`/`_retreat()`/
  /// `playFromQueue()` — avanzar dentro del MISMO contexto (siguiente pista
  /// de la misma playlist) sigue siendo una sesión válida para un lote de
  /// radio que estaba en vuelo. Es al nivel de "sesión de contexto", no al
  /// nivel de pista individual como `_playGeneration` (que sí cambia en
  /// cada pista y descartaría casi todos los lotes válidos si se
  /// reutilizara aquí).
  int _contextGeneration = 0;

  StreamSubscription<AudioEngineState>? _engineSub;
  StreamSubscription<void>? _completionSub;
  StreamSubscription<String>? _engineLogSub;
  bool _disposed = false;
  int? _restoredPositionSeconds;

  /// Id de la pista dueña de [_restoredPositionSeconds].
  ///
  /// Existe para que la posición restaurada NO pueda filtrarse a la pista
  /// siguiente (regla de `correcciones_qa_post_fase_7.md` §2.3: una ventana
  /// de supresión debe estar atada al id de su dueño o vencer sola). Sin
  /// esto, la barra de progreso "arrancaba en el segundo viejo" en cada
  /// pista posterior.
  String? _restoredPositionTrackId;

  /// Momento del último guardado de sesión disparado por el tick de
  /// posición del motor. Ventana puramente temporal: si la reproducción
  /// para, simplemente deja de guardarse — no hay ninguna bandera que
  /// alguien deba acordarse de limpiar.
  DateTime? _lastPeriodicSessionSave;

  /// Cada cuánto se persiste la posición mientras suena algo.
  ///
  /// Antes la sesión solo se guardaba en eventos discretos (play, pause,
  /// next…), así que cerrar la app en medio de una canción guardaba la
  /// posición del último evento — normalmente el segundo 0 del play.
  static const Duration _periodicSessionSaveInterval = Duration(seconds: 5);

  /// Techo de espera para que el motor termine de CARGAR una fuente
  /// (`setUrl`/`setLocalSource`).
  ///
  /// No es un reintento ni un vigilante en segundo plano (eso ya rompio el
  /// skip una vez, ver §2.1 de `correcciones_qa_post_fase_7.md`): es el mismo
  /// y unico camino de reproduccion dejando de esperar. Sin este techo, un
  /// future de carga que no completa deja el estado del motor en `loading`
  /// para siempre, y como el spinner de la UI se dibuja exactamente con
  /// `loading`/`buffering`, la cancion se queda cargando sin ningun aviso ni
  /// forma de salir salvo pulsar "siguiente".
  ///
  /// Generoso a proposito: una carga normal tarda menos de un segundo, asi
  /// que 30 s no puede cortar una reproduccion que iba a funcionar.
  static const Duration defaultEngineLoadTimeout = Duration(seconds: 30);

  final Duration _engineLoadTimeout;

  SyncoraPlayerState _state = SyncoraPlayerState.initial;

  SyncoraPlayerState get state => _state;

  // Flujo de logs para depuración.
  final StreamController<String> _logController =
      StreamController<String>.broadcast();
  Stream<String> get onLogMessage => _logController.stream;

  // Flag anti-reentrada: evita que skipToNext/skipToPrevious disparen cadenas
  // recursivas mientras una extracción está en curso.
  bool _isTransitioning = false;

  /// Generación de `_playCurrentInternal` dueña de la ventana "estoy
  /// preparando la pista siguiente" (ronda 3, hallazgo H-R3-2).
  ///
  /// Existe para los adaptadores del SO, no para la UI: entre pista y pista
  /// el camino de reproducción llama a `_engine.stop()`, y el motor emite
  /// `processingState: idle`. `audio_service` interpreta ese `idle` como
  /// "ya no hay sesión de reproducción" y **destruye la notificación,
  /// soltando el foreground service**. Eso explicaba dos síntomas de las
  /// pruebas en Android: el reproductor de la pantalla de bloqueo
  /// desapareciendo un segundo en cada cambio de pista, y —con la pantalla
  /// apagada— varios minutos de silencio entre canciones, porque sin FGS
  /// vivo el sistema congela el proceso justo mientras el isolate de
  /// extracción está resolviendo la URL siguiente.
  ///
  /// Se compara por generación (no un `bool`) porque `_playCurrentInternal`
  /// se reentra legítimamente (reintento de extracción, cascada de
  /// auto-skip): el `finally` de una llamada vieja no debe cerrar la
  /// ventana de una llamada más nueva. Y no puede quedarse pegada: la
  /// ventana la acota el propio `_engineLoadTimeout` (30 s), no una bandera
  /// que alguien deba acordarse de limpiar (§2.3 de
  /// `correcciones_qa_post_fase_7.md`).
  int? _preparingPlaybackGeneration;

  /// ¿El controlador está en medio de arrancar una pista? Lo consume
  /// `SyncoraAudioHandler` para publicar `loading` en vez de `idle` durante
  /// la transición. Ver [_preparingPlaybackGeneration].
  bool get isPreparingPlayback => _preparingPlaybackGeneration != null;

  /// Inicializa suscripciones a los streams del motor y restaura sesión guardada.
  void init() {
    _engineSub = _engine.stateStream.listen(_onEngineState);
    _completionSub = _engine.completionStream.listen((_) => _onComplete());
    _engineLogSub = _engine.logStream.listen(_log);
    _engineEventSub = _engineEvents?.listen(_onEngineEvent);
    _restoreSession();
  }

  // ----------------------------------------------------------------------
  // API pública de control y gestión de cola
  // ----------------------------------------------------------------------

  /// Reemplaza el contexto activo (playlist/álbum/etc.) y (opcionalmente)
  /// arranca la reproducción desde [startIndex].
  ///
  /// Comportamiento (D-1): [originalContextTracks] se snapshotea completo,
  /// [autoQueue] se reemplaza por lo que sigue de [startIndex] en adelante
  /// (lo anterior se descarta, nunca sonó). **`manualQueue` NO se toca** —
  /// sobrevive a cualquier cambio de contexto, y sigue teniendo prioridad
  /// sobre la automática nueva en cuanto se agote.
  Future<void> setQueue(
    List<SyncoraTrack> tracks, {
    int startIndex = 0,
    bool autoplay = true,
    String? activeContextId,
  }) async {
    _restoredPositionSeconds = null;
    _restoredPositionTrackId = null;
    // 7.C.3: setQueue() es una intervención del usuario (nuevo contexto de
    // escucha) — no debe arrastrar un conteo de fallos lógicos de la sesión
    // de escucha anterior (ver `_autoSkipsWithoutPlayback`).
    _resetLogicalFailureStreak();
    _resetAutoSkipBudget();
    // Cada llamada a setQueue() es una sesión de contexto nueva (Fase 7.B,
    // revisión: bug #1) — incrementa en AMBAS ramas (tracks.isEmpty incluida)
    // para que un lote de radio en vuelo, originado antes de este cambio de
    // contexto, se descarte al resolver.
    _contextGeneration++;
    if (tracks.isEmpty) {
      await _microFadeOut();
      await _engine.stop();
      final newHistory = _pushHistory(_state.history, _state.currentTrack, _state.currentOrigin);
      _state = SyncoraPlayerState.initial.copyWith(
        skipSilence: _state.skipSilence,
        repeatMode: _state.repeatMode,
        shuffle: _state.shuffle,
        manualQueue: _state.manualQueue,
        history: List.unmodifiable(newHistory),
        clearContext: true,
        // D-21: el marcado "no disponible esta sesión" es de sesión, no de
        // contexto — vaciar la cola no debe "olvidar" pistas ya marcadas
        // rotas mientras la app siga abierta.
        unavailableTrackIds: _state.unavailableTrackIds,
      );
      _notify();
      _saveSession();
      return;
    }

    final clampedStart = startIndex.clamp(0, tracks.length - 1);
    final newCurrent = tracks[clampedStart];
    final rest = tracks.sublist(clampedStart + 1);
    // P1.6: si shuffle ya estaba activo, la autoQueue resultante debe salir
    // mezclada — no solo la que se regenera al togglear shuffle después.
    //
    // H-R3-3 (ronda 3, bug real): en aleatorio la mezcla se hacía **solo
    // sobre lo que venía después de [startIndex]**. Tocar la pista nº 50 de
    // una playlist de 60 dejaba una cola de 10, no de 59, y las 49 anteriores
    // no volvían a sonar en toda la sesión. Es el origen de "solo se
    // reproducen ciertas canciones" y de que la radio entrara mucho antes de
    // tiempo: con 10 pistas en cola, el umbral de radio (5) se cruzaba a la
    // cuarta canción.
    //
    // En modo normal descartar lo anterior al índice SÍ es correcto y no se
    // toca: ahí el orden es el de la lista y el usuario pidió empezar por
    // ahí. En aleatorio no hay "antes" ni "después" — solo "esta primero, el
    // resto barajado".
    final List<SyncoraTrack> newAuto;
    if (_state.shuffle) {
      newAuto = [...tracks.sublist(0, clampedStart), ...rest]..shuffle();
    } else {
      newAuto = rest;
    }
    final newHistory = _pushHistory(_state.history, _state.currentTrack, _state.currentOrigin);

    _state = _state.copyWith(
      currentTrack: newCurrent,
      currentOrigin: QueueOrigin.auto,
      autoQueue: List.unmodifiable(newAuto),
      originalContextTracks: List.unmodifiable(tracks),
      history: List.unmodifiable(newHistory),
      activeContextId: activeContextId,
      clearContext: activeContextId == null,
      clearError: true,
    );
    _notify();
    _saveSession();
    if (autoplay) {
      await playCurrent();
    }
  }

  /// Salta directo a la pista en [index] de la cola [origin]. Las pistas
  /// anteriores a [index] en esa cola se descartan (nunca sonaron, no van a
  /// [SyncoraPlayerState.history]); las posteriores quedan intactas. La
  /// pista actual (si había una) sí va al historial, igual que en cualquier
  /// avance.
  ///
  /// Participa del guard [_isTransitioning] (P1.8) para que dos taps rápidos
  /// sobre la cola (o un tap que coincide con un skip en curso) no muten las
  /// colas dos veces en paralelo. `_skipSilently()` llama a la variante
  /// interna sin guard porque ya corre anidada dentro de una transición en
  /// curso (bloquearla ahí causaría un deadlock lógico).
  Future<void> playFromQueue(QueueOrigin origin, int index) async {
    if (_isTransitioning) return;
    _isTransitioning = true;
    // 7.C.3: elegir una pista de la cola a mano es una intervención del
    // usuario — no debe arrastrar un conteo de fallos lógicos viejo.
    _resetLogicalFailureStreak();
    _resetAutoSkipBudget();
    try {
      // H-R5-2: el guard cubre la mutación de la cola, no la carga.
      if (!_moveToQueueIndex(origin, index)) return;
    } finally {
      _isTransitioning = false;
    }
    await playCurrent();
  }

  Future<void> _playFromQueueInternal(QueueOrigin origin, int index) async {
    if (!_moveToQueueIndex(origin, index)) return;
    await playCurrent();
  }

  /// Parte síncrona de [playFromQueue]: deja [index] de [origin] como pista
  /// actual. Devuelve `false` si el índice no existe.
  bool _moveToQueueIndex(QueueOrigin origin, int index) {
    final sourceQueue = origin == QueueOrigin.manual ? _state.manualQueue : _state.autoQueue;
    if (index < 0 || index >= sourceQueue.length) return false;

    _restoredPositionSeconds = null;
    _restoredPositionTrackId = null;

    final target = sourceQueue[index];
    final remaining = sourceQueue.sublist(index + 1);
    final newHistory = _pushHistory(_state.history, _state.currentTrack, _state.currentOrigin);

    _state = _state.copyWith(
      currentTrack: target,
      currentOrigin: origin,
      manualQueue: origin == QueueOrigin.manual ? List.unmodifiable(remaining) : _state.manualQueue,
      autoQueue: origin == QueueOrigin.auto ? List.unmodifiable(remaining) : _state.autoQueue,
      history: List.unmodifiable(newHistory),
      clearError: true,
    );
    _notify();
    _saveSession();
    return true;
  }

  Future<void> play() async {
    // Suena algo otra vez: la pausa anterior ya no describe ningún estado
    // vigente (ver [pause] / [lastPauseWasUserInitiated]).
    _lastPauseWasUserInitiated = false;
    // Ronda 16: sin esta línea no se podía medir cuánto tardaba en sonar
    // ("abrí la app y tardó 15 s"): el registro no decía cuándo se pidió.
    _log('[Play] Play pedido${_preparingPlaybackGeneration != null ? ' (ya se prepara otra pista)' : _nothingLoaded ? ' (se carga "${_state.currentTrack?.title}")' : ''}.');
    // Ronda 14: se está preparando otra pista (setQueue, siguiente...) y esa
    // carga ya termina en play. Reanudar el motor aquí hacía sonar una
    // fracción de segundo la pista anterior, que seguía cargada en pausa hasta
    // el `stop()` de la carga nueva.
    if (_preparingPlaybackGeneration != null) return;
    if (_nothingLoaded) {
      await playCurrent();
    } else {
      await _engine.play();
    }
  }

  /// Hay pista actual pero el motor no tiene nada que reproducir: recién
  /// abierta la app (sesión restaurada) o tras un error del motor en pausa.
  ///
  /// Ronda 10: antes solo se miraba `idle`. Un error en pausa deja el motor
  /// en `error` (el controlador lo pasa a `idle`, pero el siguiente tick del
  /// motor lo vuelve a poner), y `play()` entonces no hacía nada.
  bool get _nothingLoaded {
    final ps = _state.engine.processingState;
    return _state.currentTrack != null &&
        _preparingPlaybackGeneration == null &&
        (ps == AudioProcessingState.idle || ps == AudioProcessingState.error);
  }

  /// La pausa sigue "viva" aunque el motor haya soltado la fuente por un
  /// error (ronda 10): el SO debe seguir viendo una pista en pausa, con su
  /// barra y su segundo, y no una sesión terminada. Ver
  /// `SyncoraAudioHandler._publishPlaybackState`.
  bool get isPausedAfterEngineError => _pausedAfterEngineError && _nothingLoaded;
  bool _pausedAfterEngineError = false;

  /// Pausa la reproducción.
  ///
  /// [userInitiated] distingue "el usuario pulsó pausa" de "el sistema nos
  /// quitó el foco" (ronda 3, A1). Lo consume `AudioFocusService` para no
  /// devolverle la música en la cara a alguien que la paró a propósito
  /// mientras sonaba una alarma o una llamada: al acabar la interrupción solo
  /// se reanuda si la última pausa NO fue del usuario.
  ///
  /// El valor por defecto es `true` a propósito — todos los llamadores
  /// existentes (botón del reproductor, mini reproductor, pantalla de
  /// bloqueo, barra de tareas) son acciones explícitas del usuario; el único
  /// que pasa `false` es el manejo de foco de audio.
  Future<void> pause({bool userInitiated = true}) async {
    _lastPauseWasUserInitiated = userInitiated;
    await _engine.pause();
    _saveSession();
  }

  /// ¿La última pausa la pidió el usuario (y no una interrupción del
  /// sistema)? Ver [pause]. Se limpia al volver a reproducir, así que nunca
  /// describe una pausa que ya dejó de existir.
  bool get lastPauseWasUserInitiated => _lastPauseWasUserInitiated;
  bool _lastPauseWasUserInitiated = false;

  Future<void> seek(Duration position) async {
    // Ronda 10: sin nada cargado (al reabrir la app, en PC) el motor ignora
    // el salto y la barra volvía a la posición restaurada: no se podía
    // arrastrar hasta pulsar play. Ahora el segundo elegido pasa a ser la
    // posición desde la que arranca la pista.
    final track = _state.currentTrack;
    if (track != null && _nothingLoaded) {
      _restoredPositionSeconds = position.inSeconds;
      _restoredPositionTrackId = track.id;
      _state = _state.copyWith(engine: _state.engine.copyWith(position: position));
      _notify();
      _saveSession();
      return;
    }
    await _engine.seek(position);
    _saveSession();
  }

  /// Detiene el motor y suelta la fuente, pero recuerda el segundo: el
  /// siguiente play retoma ahí.
  ///
  /// Ronda 10: tras 10 minutos en pausa, SystemUI de Android da la sesión por
  /// vencida y le manda `stop` a la app (la notificación pasa a ser el
  /// reproductor de "reanudar", sin barra). Antes eso perdía la posición y el
  /// play siguiente empezaba la canción desde 0. Lo mismo al cerrar la app
  /// desde recientes (`onTaskRemoved`).
  Future<void> stop() async {
    _pausedAfterEngineError = false;
    final track = _state.currentTrack;
    final position = _state.engine.position;
    if (track != null && position > Duration.zero) {
      _restoredPositionSeconds = position.inSeconds;
      _restoredPositionTrackId = track.id;
    }
    await _microFadeOut();
    await _engine.stop();
    _saveSession();
  }

  /// Entrada pública (tap del usuario / botón del SO).
  ///
  /// El guard [_isTransitioning] (P1.8) cubre solo la **mutación de la
  /// cola**, que es síncrona. Ronda 5 (H-R5-2): antes se sostenía durante
  /// toda la carga (2-3 s de extracción) y el segundo "siguiente" se
  /// perdía. La carga de una pista que el usuario ya dejó atrás se descarta
  /// sola por [_playGeneration], así que no hace falta esperarla.
  Future<void> skipToNext() => _skipToNext(natural: false);

  /// [natural]: la pista anterior terminó sola (único caso en el que se
  /// permite cruzar con crossfade, H-R5-1).
  Future<void> _skipToNext({required bool natural}) async {
    if (_isTransitioning) return;
    _isTransitioning = true;
    // 7.C.3: un skip manual del usuario (botón "siguiente", o el llamador
    // interno _onComplete()/resumeAfterCascadeGuard() tras una reproducción
    // lograda o una intervención explícita) no debe arrastrar un conteo de
    // fallos lógicos de una cadena de auto-skip anterior — la cascada
    // interna nunca pasa por este método público (ver docstring de
    // _advanceAndPlay), así que resetear acá nunca pisa un conteo en curso.
    _resetLogicalFailureStreak();
    _resetAutoSkipBudget();
    var released = false;
    try {
      final advanced = _advance();
      if (!advanced) {
        // Fin de ambas colas: Autoplay hace red antes de mutar la cola, así
        // que ese camino sí se queda dentro del guard.
        final handledAutoplay = await _tryAutoplay();
        if (!handledAutoplay) {
          await _engine.pause();
          _saveSession();
        }
        return;
      }
      _notify();
      _saveSession();
      _isTransitioning = false;
      released = true;
      await playCurrent(allowCrossfade: natural);
    } finally {
      if (!released) _isTransitioning = false;
    }
  }

  /// Acción "Reintentar" del aviso de guard de cascada (7.C.3): intenta
  /// avanzar una vez más a través del [skipToNext] público (guardado por
  /// [_isTransitioning] como cualquier otro skip iniciado por el usuario).
  ///
  /// Revisión de código (bug real, corregido): el reset del contador NO se
  /// hace acá antes de llamar a [skipToNext] — [skipToNext] ya lo resetea
  /// él mismo, pero recién DESPUÉS de pasar su propio guard de reentrada
  /// (`if (_isTransitioning) return;`). Resetear acá primero rompía esa
  /// garantía: si el usuario tocaba "Reintentar" dos veces rápido mientras
  /// la cascada seguía en vuelo, el segundo tap no hacía nada útil (el
  /// guard de [skipToNext] lo descartaba) pero YA había reseteado el
  /// contador a 0 — la cascada en curso necesitaba entonces 3 fallos MÁS
  /// para volver a dispararse, pudiendo posponerse indefinidamente a fuerza
  /// de taps repetidos. Delegar el reset por completo a [skipToNext] cierra
  /// ese hueco.
  Future<void> resumeAfterCascadeGuard() async {
    await skipToNext();
  }

  /// Núcleo de "avanzar y reproducir", SIN el guard de [skipToNext]. Existe
  /// por separado porque cadenas de fallos internas (notFound consecutivos
  /// en `_handleExtractionError`, error del motor en `_onEngineState`) deben
  /// poder encadenar varios avances aunque ya estén corriendo anidadas
  /// dentro de un `skipToNext()` guardado — si llamaran al `skipToNext()`
  /// público, el guard las bloquearía a sí mismas (deadlock lógico) y la
  /// cascada de auto-skip se trabaría en el primer fallo.
  Future<void> _advanceAndPlay() async {
    final advanced = _advance();
    if (!advanced) {
      // Fin de ambas colas sin repeat-all posible: intentar Autoplay con
      // recomendaciones de Deezer antes de rendirse.
      final handledAutoplay = await _tryAutoplay();
      if (!handledAutoplay) {
        await _engine.pause();
        _saveSession();
      }
      return;
    }
    _notify();
    _saveSession();
    await playCurrent();
  }

  /// Dispara Autoplay al agotarse ambas colas (sin repeat-all disponible).
  /// Las recomendaciones se anexan al final de [SyncoraPlayerState.autoQueue]
  /// y se sigue el flujo normal de avance — nunca se toca la manual.
  ///
  /// Revisión de 7.B (bug #3): el toggle de Configuración de radio debe
  /// apagar TODO el auto-relleno de `autoQueue`, no solo
  /// [_maybeFetchRadio]. Sin este chequeo, desactivar el toggle no evitaba
  /// que Autoplay (el mecanismo previo a 7.B) siguiera anexando
  /// recomendaciones de Deezer al vaciarse ambas colas del todo.
  Future<bool> _tryAutoplay() async {
    if (_deezerApi == null) return false;
    if (!(_radioEnabledGetter?.call() ?? true)) return false;
    final seedTrack = _state.currentTrack;
    if (seedTrack == null) return false;

    int? deezerTrackId = int.tryParse(seedTrack.id);

    // Si el ID no es un int válido, buscar la canción en Deezer para obtener su ID
    if (deezerTrackId == null) {
      try {
        final searchRes = await _deezerApi.search('${seedTrack.artist} ${seedTrack.title}');
        if (searchRes.tracks.isNotEmpty) {
          deezerTrackId = searchRes.tracks.first.id;
        }
      } catch (_) {}
    }

    List<DeezerTrack> recommendations = [];
    if (deezerTrackId != null && deezerTrackId > 0) {
      try {
        recommendations = await _deezerApi.getTrackRecommendations(deezerTrackId);
      } catch (e) {
        _log('[Autoplay] Error obteniendo recomendaciones: $e');
      }
    }

    if (recommendations.isEmpty) {
      try {
        recommendations = await _deezerApi.getTopCharts();
      } catch (_) {}
    }

    if (recommendations.isEmpty) return false;

    // Convertir a SyncoraTrack y filtrar canciones que ya están en alguna
    // cola o son la propia semilla, para no repetir.
    final existingIds = <String>{
      seedTrack.id,
      ..._state.manualQueue.map((t) => t.id),
      ..._state.autoQueue.map((t) => t.id),
    };
    final newTracks = recommendations
        .map((t) => t.toSyncoraTrack())
        .where((t) => !existingIds.contains(t.id))
        .toList();

    if (newTracks.isEmpty) return false;

    _log('[Autoplay] ${newTracks.length} pistas similares añadidas a la cola automáticamente.');
    final updatedAuto = List<SyncoraTrack>.from(_state.autoQueue)..addAll(newTracks);
    _state = _state.copyWith(autoQueue: List.unmodifiable(updatedAuto));

    final advanced = _advance();
    if (!advanced) return false; // no debería pasar: acabamos de anexar pistas

    _notify();
    _saveSession();
    await playCurrent();
    return true;
  }

  DateTime? _lastPrevTapTime;

  /// [restartIfPlayed]: con más de 3 s sonando, "anterior" reinicia la pista
  /// (botón). Deslizar el mini reproductor pasa `false`: el gesto enseña la
  /// canción anterior entrando, así que siempre va a ella.
  Future<void> skipToPrevious({bool restartIfPlayed = true}) async {
    if (_isTransitioning) return;
    _isTransitioning = true;
    // 7.C.3: mismo criterio que los demás entry points manuales
    // (skipToNext/playFromQueue/setQueue) — "anterior" también puede
    // terminar en _handleExtractionError si la pista anterior falla (el
    // aviso/marcado gris debe seguir aplicando igual, eso no cambia), pero
    // no debe arrastrar el conteo de una cadena de auto-skip previa hacia
    // "siguiente".
    _resetLogicalFailureStreak();
    _resetAutoSkipBudget();
    try {
      final now = DateTime.now();
      final isDoubleTap = _lastPrevTapTime != null && now.difference(_lastPrevTapTime!) < const Duration(milliseconds: 1500);
      _lastPrevTapTime = now;

      // Si llevamos >3s reproduciéndola y NO es doble tap rápido, reiniciar la pista actual.
      if (restartIfPlayed && !isDoubleTap && _state.engine.position.inSeconds > 3) {
        // Reinicio explícito del usuario: es un intento de escucha nuevo,
        // no la continuación del anterior (Fase 7.0 — hallazgo de revisión).
        final current = _state.currentTrack;
        if (current != null) _beginListenTracking(current);
        await _engine.seek(Duration.zero);
        return;
      }
      final retreated = _retreat();
      if (!retreated) {
        await _engine.seek(Duration.zero);
        return;
      }
      _notify();
      _saveSession();
      // H-R5-2: igual que en [skipToNext], el guard cubre solo la cola.
      _isTransitioning = false;
      await playCurrent();
    } finally {
      _isTransitioning = false;
    }
  }

  void setRepeatMode(SyncoraRepeatMode mode) {
    _state = _state.copyWith(repeatMode: mode);
    _notify();
    _saveSession();
  }

  void cycleRepeatMode() {
    final next = switch (_state.repeatMode) {
      SyncoraRepeatMode.off => SyncoraRepeatMode.all,
      SyncoraRepeatMode.all => SyncoraRepeatMode.one,
      SyncoraRepeatMode.one => SyncoraRepeatMode.off,
    };
    setRepeatMode(next);
  }

  /// Inserta la pista al FRENTE de la cola manual ("reproducir a
  /// continuación") — se reproducirá antes que cualquier otra pista manual
  /// ya en cola (D-1/D-2). Si no había nada sonando, la promueve de
  /// inmediato a `currentTrack` (sin arrancar reproducción — deja el estado
  /// "listo, pausado", igual que el comportamiento viejo que solo fijaba
  /// `currentIndex` sin forzar autoplay) para que no quede inalcanzable
  /// dentro de la cola.
  void playNext(SyncoraTrack track) {
    final updated = List<SyncoraTrack>.from(_state.manualQueue)..insert(0, track);
    _state = _state.copyWith(manualQueue: List.unmodifiable(updated));
    if (_state.currentTrack == null) {
      _advance();
    }
    _notify();
    _saveSession();
  }

  /// Agrega una pista al FINAL de la cola manual (FIFO, D-2): agregar A y
  /// luego B reproduce A, luego B. Mismo tratamiento que [playNext] cuando
  /// no había nada sonando (ver ahí).
  void addToQueue(SyncoraTrack track) {
    final updated = List<SyncoraTrack>.from(_state.manualQueue)..add(track);
    _state = _state.copyWith(manualQueue: List.unmodifiable(updated));
    if (_state.currentTrack == null) {
      _advance();
    }
    _notify();
    _saveSession();
  }

  /// Fase 7.F.2 -- "Crear cola con IA", modo "añadir como cola manual":
  /// agrega varias pistas ya resueltas contra Deezer al FINAL de la cola
  /// manual de una sola vez, en el orden dado (FIFO, D-2) -- equivalente a
  /// llamar [addToQueue] una vez por pista, pero en una sola mutación/
  /// notificación en vez de una por pista. Mismo tratamiento que
  /// [addToQueue] cuando no había nada sonando (promueve la primera a
  /// `currentTrack`, sin autoplay).
  void addAllToQueue(List<SyncoraTrack> tracks) {
    if (tracks.isEmpty) return;
    final updated = List<SyncoraTrack>.from(_state.manualQueue)..addAll(tracks);
    _state = _state.copyWith(manualQueue: List.unmodifiable(updated));
    if (_state.currentTrack == null) {
      _advance();
    }
    _notify();
    _saveSession();
  }

  /// Fase 7.F.2 -- "Crear cola con IA", modo "intercalar" (D-9): mezcla
  /// [tracks] (ya resueltas contra Deezer) DENTRO de la cola automática
  /// existente -- nunca toca `manualQueue` (D-1).
  ///
  /// Ronda 4: el paso vuelve a ser FIJO, 2 pistas de la cola por cada
  /// sugerencia (ver el comentario en el cuerpo). Historia: antes era
  /// adaptativo (`autoQueue.length ~/ tracks.length`), no un "cada 3" fijo: con un paso fijo, en el
  /// caso de uso principal (atajo "Mejorar esta cola" -> 25 sugerencias
  /// contra una `autoQueue` típica bastante más corta) casi todo el sobrante
  /// terminaba pegado en un solo bloque al final, sin ninguna sensación de
  /// intercalado real (hallazgo de la revisión independiente de 7.F.2, no
  /// estaba en el plan original). El paso adaptativo reparte las
  /// sugerencias a lo largo de TODA la cola automática existente; solo
  /// queda un bloque residual al final cuando hay estructuralmente más
  /// sugerencias que huecos posibles (`autoQueue` muy corta).
  void interleaveIntoAutoQueue(List<SyncoraTrack> tracks, {int stride = 2}) {
    if (tracks.isEmpty) return;
    final current = _state.autoQueue;
    final result = <SyncoraTrack>[];
    if (current.isEmpty) {
      result.addAll(tracks);
    } else {
      // Ronda 4 (decisión del usuario): 2 pistas de la cola por cada
      // sugerencia, desde el principio. El paso adaptativo (H-8) repartía las
      // sugerencias a lo largo de TODA la cola: con 600 pistas en cola y 25
      // sugerencias salía una cada 24 canciones y la mejora no se notaba. Lo
      // que no cabe (más sugerencias que la mitad de la cola) va al final.
      var suggestionIndex = 0;
      for (var i = 0; i < current.length; i++) {
        result.add(current[i]);
        if ((i + 1) % stride == 0 && suggestionIndex < tracks.length) {
          result.add(tracks[suggestionIndex]);
          suggestionIndex++;
        }
      }
      while (suggestionIndex < tracks.length) {
        result.add(tracks[suggestionIndex]);
        suggestionIndex++;
      }
    }
    _state = _state.copyWith(autoQueue: List.unmodifiable(result));
    // D-1: si no hay nada sonando, arrancar reproducción es un efecto
    // esperado (mismo tratamiento que `addToQueue`/`addAllToQueue`) -- pero
    // SOLO si la cola manual también está vacía. Con `manualQueue` no vacía
    // (ej. tras restaurar una sesión con `currentTrack` null pero pistas
    // pendientes en "A continuación", ver `_restoreSession`), `_advance()`
    // promovería una pista de la cola manual del usuario a "sonando ahora"
    // como efecto secundario de una operación de IA sobre la automática --
    // exactamente lo que D-1 prohíbe. La manual mantiene su prioridad
    // normal de reproducción intacta para cuando el usuario sí le dé play.
    if (_state.currentTrack == null && _state.manualQueue.isEmpty) {
      _advance();
    }
    _notify();
    _saveSession();
  }

  /// Ronda 5: "Mejorar cola" rápida, sin IA (estilo Smart Shuffle).
  ///
  /// Pide a la radio de Deezer (el mismo [RadioService] de la cola infinita,
  /// semillas ponderadas por los artistas del contexto) canciones que no estén
  /// ya en la cola, el contexto ni el historial, y las intercala en la cola
  /// automática: una recomendación cada [stride] canciones. Nunca toca la
  /// cola manual (D-1). Devuelve cuántas se agregaron.
  Future<int> improveQueueWithRecommendations({int stride = 3}) async {
    final service = _radioService;
    if (service == null) return 0;
    final current = _state.currentTrack;
    final contextTracks = _state.originalContextTracks.isNotEmpty
        ? _state.originalContextTracks
        : [?current, ..._state.manualQueue, ..._state.autoQueue];
    if (contextTracks.isEmpty) return 0;

    final excludeIds = <String>{
      ..._state.manualQueue.map((t) => t.id),
      ..._state.autoQueue.map((t) => t.id),
      ..._state.originalContextTracks.map((t) => t.id),
      ..._state.history.map((h) => h.track.id),
      ..._recentRadioSuggestions,
      ?current?.id,
    };
    // Suficientes para cubrir la parte de la cola que de verdad se va a
    // escuchar pronto: entre 10 y 50 (uno o dos lotes de radio).
    final wanted = (_state.autoQueue.length ~/ stride).clamp(10, 50);
    final requestGeneration = _contextGeneration;

    final picked = <SyncoraTrack>[];
    for (var round = 0; round < 2 && picked.length < wanted; round++) {
      final batch = await service.generateBatch(
        contextTracks: contextTracks,
        excludeIds: {...excludeIds, ...picked.map((t) => t.id)},
      );
      if (_disposed || requestGeneration != _contextGeneration) return 0;
      if (batch.isEmpty) break;
      picked.addAll(batch.take(wanted - picked.length));
    }
    if (picked.isEmpty) return 0;

    _rememberRadioSuggestions(picked.map((t) => t.id));
    interleaveIntoAutoQueue(
      [for (final t in picked) t.copyWith(isSuggested: true)],
      stride: stride,
    );
    return picked.length;
  }

  /// Reordena elementos SOLO dentro de la cola [origin] — no se permite
  /// arrastrar entre secciones (7.A.10).
  void reorderQueue(QueueOrigin origin, int oldIndex, int newIndex) {
    final source = origin == QueueOrigin.manual ? _state.manualQueue : _state.autoQueue;
    if (oldIndex < 0 || oldIndex >= source.length) return;

    int targetIndex = newIndex;
    if (oldIndex < targetIndex) {
      targetIndex -= 1;
    }
    if (targetIndex < 0 || targetIndex >= source.length) return;
    if (oldIndex == targetIndex) return;

    final updated = List<SyncoraTrack>.from(source);
    final track = updated.removeAt(oldIndex);
    updated.insert(targetIndex, track);

    if (origin == QueueOrigin.manual) {
      _state = _state.copyWith(manualQueue: List.unmodifiable(updated));
    } else {
      _state = _state.copyWith(autoQueue: List.unmodifiable(updated));
    }
    _notify();
    _saveSession();
  }

bool get _isTestEnv {
  try {
    final name = WidgetsBinding.instance.runtimeType.toString();
    return name.contains('Test') || name.contains('Automated');
  } catch (_) {
    return true;
  }
}

  /// Micro fade-out de audio (120-150ms) antes de cambiar de pista o detener el motor.
  ///
  /// Se ejecuta a nivel interno del motor de audio ([AudioEngine.microFadeOut]) sin alterar
  /// el volumen canónico/observable de la UI, evitando cualquier artefacto pop/corte abrupto
  /// y garantizando que la barra de volumen no se mueva visualmente ni parpadee el botón de play/pause.
  Future<void> _microFadeOut() async {
    if (!_state.engine.playing || _isTestEnv) return;
    try {
      await _engine.microFadeOut();
    } catch (e) {
      _log('[Audio] Error en micro fade-out: $e');
    }
  }

  /// Elimina una pista de la cola [origin] sin afectar `currentTrack` ni el
  /// historial — nunca estuvo sonando.
  void removeFromQueue(QueueOrigin origin, int index) {
    final source = origin == QueueOrigin.manual ? _state.manualQueue : _state.autoQueue;
    if (index < 0 || index >= source.length) return;

    final updated = List<SyncoraTrack>.from(source)..removeAt(index);
    if (origin == QueueOrigin.manual) {
      _state = _state.copyWith(manualQueue: List.unmodifiable(updated));
    } else {
      _state = _state.copyWith(autoQueue: List.unmodifiable(updated));
    }
    _notify();
    _saveSession();
  }

  /// Vacía solo la cola manual (D-1: lo que el usuario agregó a mano) —
  /// nunca la automática ni `originalContextTracks`. La cola automática
  /// sigue avanzando con el contexto/playlist activo; limpiarla también no
  /// es lo que el botón "Limpiar cola" promete, y requeriría que el usuario
  /// cambie explícitamente de contexto (D-1). No toca `currentTrack` ni el
  /// historial.
  void clearQueue() {
    _state = _state.copyWith(manualQueue: const []);
    _notify();
    _saveSession();
  }

  /// Cambio de cuenta (cerrar sesión o entrar con otra): la pista actual,
  /// las dos colas y el historial de "anterior" eran de la cuenta que se va,
  /// así que se vacía todo — la cola manual también, a diferencia de
  /// [setQueue] con lista vacía. Repetir y aleatorio se conservan porque son
  /// preferencias del dispositivo, igual que en ese camino.
  ///
  /// Cierra antes la escucha en curso y espera a que su duración quede en
  /// Drift, para que el cierre de sesión pueda subirla todavía.
  Future<void> resetForAccountChange() async {
    _resetLogicalFailureStreak();
    _resetAutoSkipBudget();
    _contextGeneration++;
    _finalizeListenEntry();
    _listenTrackedTrack = null;
    await _pendingListenFinalize;
    await _microFadeOut();
    await _engine.stop();
    _state = SyncoraPlayerState.initial.copyWith(
      skipSilence: _state.skipSilence,
      repeatMode: _state.repeatMode,
      shuffle: _state.shuffle,
    );
    _notify();
    _saveSession();
  }

  void setShuffle(bool enabled) {
    final reordered = _reorderAutoQueueForShuffle(enabled);
    _state = _state.copyWith(shuffle: enabled, autoQueue: List.unmodifiable(reordered));
    _notify();
    _saveSession();
  }

  void toggleShuffle() {
    setShuffle(!_state.shuffle);
  }

  /// Reordena `autoQueue` in-place al cambiar shuffle↔normal.
  ///
  /// P0.1 (bug corregido): la versión anterior DERIVABA la nueva `autoQueue`
  /// filtrando `originalContextTracks` — cualquier pista de `autoQueue` que
  /// no viniera de ahí (ej. las recomendaciones que anexa `_tryAutoplay()`)
  /// desaparecía por completo al togglear shuffle. Ahora se reordena/mezcla
  /// la `autoQueue` **actual** directamente: con shuffle, se mezcla tal
  /// cual; sin shuffle, se usa `originalContextTracks` solo como orden
  /// canónico para las pistas que vienen de ahí, preservando cualquier
  /// extra en su orden relativo actual, al final. Compara por `.id` porque
  /// `SyncoraTrack` no tiene `==` de valor.
  ///
  /// ## Asimetría deliberada con `setQueue` (ronda 3, anotada en revisión)
  ///
  /// Desde B1, tocar una pista **con aleatorio ya activo** arma la cola con la
  /// playlist ENTERA menos la que suena. Activar aleatorio **a mitad de
  /// reproducción**, en cambio, sigue mezclando solo lo que quedaba en cola,
  /// sin recuperar lo anterior a la pista actual. Son dos acciones distintas y
  /// se comportan distinto a propósito:
  ///
  /// - `setQueue` es "empiezo una escucha nueva, en aleatorio" → toda la
  ///   playlist entra en juego.
  /// - `setShuffle(true)` es "randomiza lo que me queda de esta sesión" → lo
  ///   ya escuchado no vuelve, igual que no vuelve al pulsar aleatorio en
  ///   cualquier otro reproductor.
  ///
  /// Queda anotado aquí porque la asimetría es fácil de leer como un bug.
  List<SyncoraTrack> _reorderAutoQueueForShuffle(bool shuffle) {
    final current = List<SyncoraTrack>.from(_state.autoQueue);
    if (shuffle) {
      current.shuffle();
      return current;
    }

    final currentIds = current.map((t) => t.id).toSet();
    final canonical = _state.originalContextTracks.where((t) => currentIds.contains(t.id)).toList();
    final canonicalIds = canonical.map((t) => t.id).toSet();
    final extras = current.where((t) => !canonicalIds.contains(t.id)).toList();
    return [...canonical, ...extras];
  }

  Future<void> setSpeed(double speed) => _engine.setSpeed(speed);
  Future<void> setVolume(double volume) => _engine.setVolume(volume);

  void clearError() {
    _state = _state.copyWith(clearError: true);
    _notify();
  }

  /// Quita la marca "no disponible esta sesión" (D-21) de [trackId].
  ///
  /// El marcado sigue siendo de sesión y sin persistir, pero hasta la ronda 3
  /// **no tenía salida**: una pista marcada por un fallo puntual de
  /// extracción quedaba bloqueada en toda la UI hasta reiniciar la app
  /// (reportado en pruebas de Android: *"la canción aparecía no disponible,
  /// reiniciar la app lo arregló"*). Ahora tocarla explícitamente limpia la
  /// marca y vuelve a intentarlo: el reintento lo decide el usuario, que es
  /// la misma regla que ya aplica al reintento tras un fallo de carga.
  void clearUnavailable(String trackId) {
    if (!_state.unavailableTrackIds.contains(trackId)) return;
    final updated = Set<String>.from(_state.unavailableTrackIds)..remove(trackId);
    _state = _state.copyWith(unavailableTrackIds: Set.unmodifiable(updated));
    _notify();
  }

  // ----------------------------------------------------------------------
  // Lógica interna de avance/retroceso de cola (Fase 7.A)
  // ----------------------------------------------------------------------

  /// Empuja [track] (con su [origin]) al historial, respetando el cupo de
  /// [_historyCap] (descarta la entrada más antigua al superarlo). `null` en
  /// [origin] se trata como `auto` (no debería ocurrir en la práctica, es
  /// una red de seguridad). Si [track] es `null` (nada sonaba), no hace nada.
  List<HistoryEntry> _pushHistory(List<HistoryEntry> history, SyncoraTrack? track, QueueOrigin? origin) {
    if (track == null) return history;
    final updated = List<HistoryEntry>.from(history)
      ..add(HistoryEntry(track, origin ?? QueueOrigin.auto));
    if (updated.length > _historyCap) {
      updated.removeAt(0);
    }
    return updated;
  }

  /// Espía, de SOLO LECTURA (sin mutar `_state`), cuál sería la próxima
  /// pista si se avanzara ahora mismo — misma prioridad que [_advance]
  /// (manual antes que automática, D-1). Si ambas colas están vacías,
  /// devuelve `null` incluso cuando repeat-all podría regenerar la
  /// automática desde `originalContextTracks` — esa regeneración es una
  /// MUTACIÓN real (además de potencialmente mezclar con shuffle), así que
  /// no se puede "espiar" sin comprometerse; solo [_advance] la ejecuta de
  /// verdad, cuando el avance ya es definitivo.
  ///
  /// Fase 7.D (rediseño): [_advance] y el chequeo preventivo de crossfade
  /// (`_maybeCrossfadeProactively`) comparten esta única función para no
  /// duplicar la lógica de prioridad manual-antes-que-auto en dos sitios.
  (SyncoraTrack, QueueOrigin)? _peekNext() {
    if (_state.manualQueue.isNotEmpty) {
      return (_state.manualQueue.first, QueueOrigin.manual);
    }
    if (_state.autoQueue.isNotEmpty) {
      return (_state.autoQueue.first, QueueOrigin.auto);
    }
    return null;
  }

  /// Avanza a la siguiente pista respetando D-1 (manual antes que
  /// automática) y D-3 (regenerar la automática desde el contexto si
  /// repeat-all agotó ambas colas). Muta `_state`
  /// (currentTrack/currentOrigin/colas/historial) pero **no** notifica,
  /// guarda sesión ni llama a [playCurrent] — el llamador decide (
  /// [skipToNext] reproduce de inmediato; `_skipSilently` itera sin
  /// reproducir hasta encontrar una pista descargada).
  ///
  /// Devuelve `false` si no hay ninguna pista siguiente disponible.
  bool _advance() {
    var peeked = _peekNext();
    if (peeked == null &&
        _state.repeatMode == SyncoraRepeatMode.all &&
        _state.originalContextTracks.isNotEmpty) {
      // Ambas colas agotadas pero hay repeat-all: acá sí se ejecuta la
      // regeneración real (a diferencia de [_peekNext], que nunca la hace)
      // y se vuelve a espiar ahora que `autoQueue` ya tiene contenido.
      final regenerated = List<SyncoraTrack>.from(_state.originalContextTracks);
      if (_state.shuffle) regenerated.shuffle();
      _state = _state.copyWith(autoQueue: List.unmodifiable(regenerated));
      peeked = _peekNext();
    }
    if (peeked == null) return false;

    final (next, nextOrigin) = peeked;
    // `peeked` es siempre el primero de su cola (ver [_peekNext]) y no hay
    // ningún `await` entre el peek y este punto, así que sigue estando ahí
    // — [_commitAdvanceTo] lo remueve por id, lo que en este caso coincide
    // exactamente con removerlo por posición (índice 0).
    _commitAdvanceTo(next, nextOrigin);
    return true;
  }

  /// Aplica la mutación de "avanzar a [track]" (empujar la actual al
  /// historial, sacar [track] de su cola de [origin], actualizar
  /// `currentTrack`/`currentOrigin`) — el núcleo compartido detrás de
  /// [_advance].
  ///
  /// Fase 7.D (rediseño): el crossfade preventivo también usa esto
  /// directamente (no pasando por [_advance]) porque necesita confirmar el
  /// avance hacia una pista EXACTA que ya peekeó y verificó como
  /// descargada — pueden haber pasado varios ticks entre ese peek y este
  /// punto (el chequeo de descarga es async), tiempo en el que la cola
  /// pudo reordenarse desde la pantalla de Cola. Por eso remueve por **id**
  /// en vez de por posición: si [track] ya no está en su cola de origen
  /// (la quitaron mientras tanto), igual se confirma como `currentTrack`
  /// (el motor ya se comprometió a reproducirla) pero no se toca la cola
  /// de más.
  void _commitAdvanceTo(SyncoraTrack track, QueueOrigin origin) {
    final newHistory = _pushHistory(_state.history, _state.currentTrack, _state.currentOrigin);

    List<SyncoraTrack> newManual = _state.manualQueue;
    List<SyncoraTrack> newAuto = _state.autoQueue;
    if (origin == QueueOrigin.manual) {
      final idx = _state.manualQueue.indexWhere((t) => t.id == track.id);
      if (idx != -1) {
        newManual = List<SyncoraTrack>.from(_state.manualQueue)..removeAt(idx);
      }
    } else {
      final idx = _state.autoQueue.indexWhere((t) => t.id == track.id);
      if (idx != -1) {
        newAuto = List<SyncoraTrack>.from(_state.autoQueue)..removeAt(idx);
      }
    }

    _state = _state.copyWith(
      currentTrack: track,
      currentOrigin: origin,
      manualQueue: List.unmodifiable(newManual),
      autoQueue: List.unmodifiable(newAuto),
      history: List.unmodifiable(newHistory),
      clearError: true,
    );
  }

  /// Retrocede a la última pista del historial (D-3): al volver desde una
  /// pista manual, regresa a esa pista manual, no a la automática. La pista
  /// actual (si había una) vuelve al FRENTE de SU PROPIA cola de origen, así
  /// "siguiente" tras un "anterior" reproduce la misma pista de la que
  /// veníamos. Igual que [_advance], no notifica ni reproduce.
  ///
  /// Devuelve `false` si el historial está vacío.
  bool _retreat() {
    if (_state.history.isEmpty) return false;

    final newHistory = List<HistoryEntry>.from(_state.history);
    final entry = newHistory.removeLast();

    List<SyncoraTrack> newManual = _state.manualQueue;
    List<SyncoraTrack> newAuto = _state.autoQueue;
    final current = _state.currentTrack;
    if (current != null) {
      if (_state.currentOrigin == QueueOrigin.manual) {
        newManual = List<SyncoraTrack>.from(_state.manualQueue)..insert(0, current);
      } else {
        newAuto = List<SyncoraTrack>.from(_state.autoQueue)..insert(0, current);
      }
    }

    _state = _state.copyWith(
      currentTrack: entry.track,
      currentOrigin: entry.origin,
      manualQueue: List.unmodifiable(newManual),
      autoQueue: List.unmodifiable(newAuto),
      history: List.unmodifiable(newHistory),
      clearError: true,
    );
    return true;
  }

  // ----------------------------------------------------------------------
  // Lógica interna & Persistencia de Sesión
  // ----------------------------------------------------------------------

  void _saveSession() {
    _sessionStorage.saveSession(
      currentTrack: _state.currentTrack,
      currentOrigin: _state.currentOrigin,
      manualQueue: _state.manualQueue,
      autoQueue: _state.autoQueue,
      originalContextTracks: _state.originalContextTracks,
      history: _state.history,
      positionSeconds: _state.engine.position.inSeconds,
      volume: _state.engine.volume,
      repeatMode: _state.repeatMode,
      shuffle: _state.shuffle,
      activeContextId: _state.activeContextId,
    );
  }

  Future<void> _restoreSession() async {
    final session = await _sessionStorage.loadSession();
    if (session == null) return;
    if (session.currentTrack == null && session.manualQueue.isEmpty && session.autoQueue.isEmpty) {
      return;
    }

    // P2: solo tiene sentido "recordar" una posición a restaurar si hay una
    // pista a la que aplicarla — sin esto, una sesión con manualQueue no
    // vacía pero currentTrack null (ej. tras un setQueue([]) guardado)
    // dejaba `_restoredPositionSeconds` seteado sin destino.
    if (session.currentTrack != null) {
      _restoredPositionSeconds = session.positionSeconds;
      _restoredPositionTrackId = session.currentTrack!.id;
    }
    final restoredDuration = session.currentTrack?.duration ?? Duration.zero;

    _state = _state.copyWith(
      currentTrack: session.currentTrack,
      clearCurrentTrack: session.currentTrack == null,
      currentOrigin: session.currentOrigin,
      clearCurrentOrigin: session.currentOrigin == null,
      manualQueue: List.unmodifiable(session.manualQueue),
      autoQueue: List.unmodifiable(session.autoQueue),
      originalContextTracks: List.unmodifiable(session.originalContextTracks),
      history: List.unmodifiable(session.history),
      repeatMode: session.repeatMode,
      shuffle: session.shuffle,
      activeContextId: session.activeContextId,
      clearContext: session.activeContextId == null,
      engine: _state.engine.copyWith(
        position: Duration(seconds: session.positionSeconds),
        duration: restoredDuration,
        volume: session.volume,
        playing: false,
        processingState: AudioProcessingState.idle,
      ),
      clearError: true,
    );
    await _engine.setVolume(session.volume);
    _notify();
    _log('[Session] Sesión restaurada: ${_state.manualQueue.length + _state.autoQueue.length} '
        'pistas en cola, posición: ${session.positionSeconds}s, volumen: ${session.volume} (pausado)');

    if (session.currentTrack != null) {
      _prewarmSessionTrack(session.currentTrack!);
    }
  }

  /// Ids de todo lo que ya sonó en esta sesión de contexto (historial + la
  /// pista actual). Compartido por la red de seguridad de restauración (B2) y
  /// por [regenerateAutoQueue] (B4).
  Set<String> _playedContextIds() => {
        ..._state.history.map((h) => h.track.id),
        if (_state.currentTrack != null) _state.currentTrack!.id,
      };

  // ------------------------------------------------------------------
  // Por qué NO hay una "red de seguridad" que repueble la cola al restaurar
  // (ronda 3, B2 — retirado tras la revisión independiente)
  // ------------------------------------------------------------------
  //
  // La primera versión de B2 repoblaba `autoQueue` desde el contexto cuando la
  // cola restaurada no conservaba ninguna pista de él. La idea era reparar las
  // sesiones guardadas por versiones afectadas por H-R3-3 (donde la cola se
  // creaba recortada y acababa siendo solo radio).
  //
  // La revisión encontró que esa condición también la cumple un caso
  // perfectamente legítimo: **el usuario vació la cola a mano**. Deslizar para
  // eliminar las pistas que no quiere dejaba `autoQueue` sin contexto, y al
  // siguiente arranque la red de seguridad se las devolvía todas. Es decir,
  // deshacía en silencio una acción explícita del usuario, en cada reinicio y
  // para siempre.
  //
  // Distinguir ambos casos exigiría persistir "qué quitó el usuario a mano",
  // o sea estado nuevo en `PlayerSessionData` (y con ello invalidar las
  // sesiones guardadas) para atender un problema de MIGRACIÓN puntual: una
  // sesión afectada por H-R3-3 se arregla sola en cuanto el usuario vuelve a
  // tocar una playlist, porque eso llama a `setQueue()` y regenera la cola
  // entera y ya corregida. No compensa: cambiar un comportamiento permanente
  // y equivocado por una comodidad de una sola vez.
  //
  // La restauración, por tanto, es **continuidad exacta y nada más** (que es
  // además lo que se decidió como comportamiento de producto): se restaura lo
  // guardado tal cual. Para rehacer la cola a voluntad está
  // [regenerateAutoQueue], que es una acción explícita del usuario.

  /// Rehace la cola automática desde el contexto activo (ronda 3, B4).
  ///
  /// Pensado para los dos modos en que la cola "se siente rancia": aleatorio
  /// (quiero otra mezcla) y radio (quiero otras recomendaciones). Descarta el
  /// bloque de radio vigente, porque si no lo hiciera el usuario seguiría
  /// viendo exactamente las mismas sugerencias.
  ///
  /// Invariantes que respeta:
  /// - **No toca la cola manual** (D-2): lo que el usuario encoló a mano
  ///   sobrevive a cualquier regeneración, igual que sobrevive a un cambio de
  ///   playlist o de shuffle.
  /// - **No toca la pista que suena**: regenerar no es saltar.
  ///
  /// **Si ya sonó todo el contexto** (estás en la última pista y lo que queda
  /// es radio), regenerar NO repone la playlist desde el principio: descarta
  /// el bloque de radio y pide uno nuevo. Reponerla era lo que hacía antes y
  /// se sentía raro con razón — estando en la última canción, "regenerar
  /// cola" no debería devolverte media playlist que acabas de escuchar; lo
  /// que quieres a esa altura son otras recomendaciones.
  ///
  /// Con la radio desactivada en Configuración no hay recomendaciones que
  /// pedir, así que ahí sí se rehace con el contexto completo: es preferible
  /// a que el botón deje la cola vacía.
  ///
  /// Devuelve `false` si no hay contexto del que regenerar (la UI usa eso para
  /// no ofrecer la acción).
  bool regenerateAutoQueue() {
    final context = _state.originalContextTracks;
    if (context.isEmpty) return false;

    // Revisión de la ronda 3 (P2): sin esto, un lote de radio que ya estuviera
    // en vuelo al pulsar el botón se anexaba igual al resolver, reintroduciendo
    // en silencio las mismas sugerencias que "regenerar" acababa de descartar.
    // `_fetchRadioBatch` descarta su resultado cuando la generación de contexto
    // cambió, así que incrementarla aquí es exactamente el mecanismo que ya
    // existe para `setQueue()`.
    _contextGeneration++;

    final played = _playedContextIds();
    var regenerated = context.where((t) => !played.contains(t.id)).toList();

    // ¿Ya estamos escuchando radio? Se decide por la pista que SUENA, no por
    // si quedan pistas del contexto sin marcar como escuchadas (ronda 3 bis).
    // El historial está acotado a 50 entradas, así que en una playlist larga
    // las primeras se caen de él y `regenerated` volvía a salir no vacío aun
    // estando de lleno en la radio: el botón reponía playlist en vez de pedir
    // sugerencias nuevas, que es lo que se espera a esa altura.
    //
    // Ronda 5: "no está en el contexto" no basta. Una recomendación de
    // "Mejorar cola", una canción pedida a la IA o cualquier cosa de la cola
    // manual tampoco están en el contexto, y con eso el botón tiraba la
    // playlist y dejaba solo radio. Radio es solo lo que vino de la cola
    // automática sin ser una recomendación intercalada.
    final current = _state.currentTrack;
    final playingRadio = current != null &&
        _state.currentOrigin != QueueOrigin.manual &&
        !current.isSuggested &&
        !current.isAiGenerated &&
        !context.any((t) => t.id == current.id);

    if (playingRadio || regenerated.isEmpty) {
      final radioEnabled = _radioEnabledGetter?.call() ?? true;
      if (radioEnabled) {
        // Contexto agotado + radio disponible: vaciar es lo correcto. El
        // `_maybeFetchRadio()` del final rellena con un lote nuevo, y el
        // `_contextGeneration++` de arriba garantiza que el lote viejo que
        // pudiera estar en vuelo se descarte.
        _state = _state.copyWith(autoQueue: const []);
        _log('[Queue] Radio en curso: se descarta el lote vigente y se pide uno nuevo.');
        _notify();
        _saveSession();
        // `force`: el guard de concurrencia sale sobrando aquí. Es una acción
        // explícita del usuario y el lote en vuelo (si lo hay) ya quedó
        // invalidado por el `_contextGeneration++` de arriba.
        _maybeFetchRadio(force: true);
        return true;
      }
      regenerated = List<SyncoraTrack>.from(context)
        ..removeWhere((t) => t.id == _state.currentTrack?.id);
    }
    if (_state.shuffle) regenerated.shuffle();

    _state = _state.copyWith(autoQueue: List.unmodifiable(regenerated));
    _log('[Queue] Cola automática regenerada: ${regenerated.length} pistas '
        '(shuffle: ${_state.shuffle}).');
    _notify();
    _saveSession();
    // La cola quedó otra vez por encima del umbral, así que la radio no se
    // dispara ya; volverá a hacerlo sola cuando el contexto se agote.
    _maybeFetchRadio();
    return true;
  }

  /// Precalienta silenciosamente la extracción de la URL en segundo plano tras restaurar sesión,
  /// de modo que al pulsar Play la pista comience a sonar de inmediato sin demora.
  void _prewarmSessionTrack(SyncoraTrack track) {
    unawaited(() async {
      try {
        final trackDeezerId = int.tryParse(track.id) ?? track.id.hashCode.abs();
        if (_downloadedTrackDao != null && trackDeezerId > 0) {
          final downloaded = await _downloadedTrackDao.getByTrackId(trackDeezerId);
          if (downloaded != null && downloaded.downloadState == 2 && downloaded.localAudioPath.isNotEmpty) {
            return;
          }
        }
        final isConnected = _isConnectedGetter?.call() ?? true;
        if (!isConnected) return;

        String targetId = (track.youtubeVideoId != null && track.youtubeVideoId!.isNotEmpty)
            ? track.youtubeVideoId!
            : track.id;

        _log('[Session] Precalentando extracción en segundo plano para ${track.title}...');
        await _extractionService.extractUrl(
          targetId,
          trackTitle: track.title,
          trackArtist: track.artist,
          durationSeconds: track.duration?.inSeconds,
          priority: ExtractionPriority.streaming,
        );
      } catch (e) {
        _log('[Session] Precalentamiento de sesión ignorado: $e');
      }
    }());
  }

  /// Salto silencioso automático cuando se intenta reproducir una pista no
  /// descargada estando offline (Fase 6, adaptado al modelo dual en 7.A).
  ///
  /// P0.2 (bug corregido): la versión anterior llamaba a `_advance()` en
  /// cada iteración de prueba — eso consumía de verdad las colas (incluida
  /// la MANUAL, violando D-1: una pista manual sin descargar quedaba
  /// eliminada para siempre solo por probarla) y mandaba cada intento
  /// fallido al historial pese a nunca haber sonado. Ahora el bucle es de
  /// solo-lectura mientras evalúa candidatos: recorre `manualQueue` primero
  /// (D-1), luego `autoQueue`, y solo muta el estado UNA VEZ que encuentra
  /// un candidato realmente descargado, vía `_playFromQueueInternal` (que ya
  /// descarta correctamente lo anterior al índice encontrado sin tocar el
  /// historial, porque esas pistas nunca sonaron). Si ninguna cola tiene
  /// nada descargado, el estado queda "nada sonando" (`currentTrack` null)
  /// en vez de apuntar a una pista que nunca va a reproducirse.
  Future<void> _skipSilently() async {
    final evaluatedIds = <String>{};

    Future<bool> isDownloaded(SyncoraTrack track) async {
      if (_downloadedTrackDao == null) return false;
      // No repetir la consulta al DAO para el mismo id dentro de este mismo
      // bucle (ej. la misma pista agregada dos veces a la cola).
      if (!evaluatedIds.add(track.id)) return false;
      final trackDeezerId = int.tryParse(track.id) ?? track.id.hashCode.abs();
      try {
        final downloaded = await _downloadedTrackDao.getByTrackId(trackDeezerId);
        return downloaded != null && downloaded.downloadState == 2 && downloaded.localAudioPath.isNotEmpty;
      } catch (_) {
        return false;
      }
    }

    for (var i = 0; i < _state.manualQueue.length; i++) {
      if (await isDownloaded(_state.manualQueue[i])) {
        _log('[OfflineSkip] Pista manual descargada encontrada: ${_state.manualQueue[i].title}');
        await _playFromQueueInternal(QueueOrigin.manual, i);
        return;
      }
    }

    for (var i = 0; i < _state.autoQueue.length; i++) {
      if (await isDownloaded(_state.autoQueue[i])) {
        _log('[OfflineSkip] Pista automática descargada encontrada: ${_state.autoQueue[i].title}');
        await _playFromQueueInternal(QueueOrigin.auto, i);
        return;
      }
    }

    await _engine.stop();
    _state = _state.copyWith(
      clearError: true,
      clearCurrentTrack: true,
      clearCurrentOrigin: true,
    );
    _notify();
    _saveSession();
  }


  // Guard contra condiciones de carrera: si el usuario cambia de pista
  // mientras una extracción anterior sigue en curso (Fase C hizo que
  // resolver una pista sin match bueno pueda tardar bastante más — top-3
  // candidatos, cada uno con su propio ciclo de clientes/reintentos), esa
  // extracción vieja no debe pisar el motor de audio cuando por fin
  // resuelva. Cada `playCurrent()` reclama una "generación" propia al
  // entrar; solo la más reciente puede tocar `_engine` o disparar
  // `skipToNext()` por error. Sin esto, una extracción lenta y ya obsoleta
  // puede sobrescribir en silencio la pista que el usuario eligió después.
  int _playGeneration = 0;

  // ----------------------------------------------------------------------
  // Registro de historial de escucha (Fase 7.0.2)
  // ----------------------------------------------------------------------
  //
  // Mide tiempo de audio REALMENTE reproducido (no wall-clock ni
  // `position` final - inicial) sumando únicamente los avances "naturales" y
  // pequeños de `engine.position` entre actualizaciones consecutivas del
  // motor mientras está reproduciendo. Un seek (adelante o atrás) produce un
  // salto de posición incompatible con el reloj y se ignora — así un
  // seek de 0:10 a 3:00 no suma como 2:50 de escucha real, y retroceder a
  // repetir un fragmento ya escuchado simplemente sigue sumando tiempo real
  // (no hay "doble conteo" que evitar ahí: lo que se evita es volver a
  // llamar recordEntry() para la misma instancia de reproducción una vez que
  // ya se disparó, vía `_listenRecorded`). Pausar no acumula nada porque solo
  // se suma cuando `engineState.playing` es true; reanudar continúa desde la
  // posición donde se pausó sin perder lo ya acumulado.
  /// Holgura sobre el tiempo real transcurrido al decidir si un salto de
  /// posición es natural (H-S1).
  ///
  /// El filtro original descartaba **todo** delta mayor a
  /// [kMaxNaturalPositionJump]. Eso funciona mientras el motor emita
  /// posición cada pocos cientos de ms, pero no es lo que pasa siempre: con
  /// la pantalla apagada en Android el isolate se ralentiza, y `media_kit`
  /// (Windows) y `just_audio` (Android) tienen cadencias distintas de por sí.
  /// Un tick que llega 12 s tarde producía un delta de 12 s que se tiraba
  /// entero — se perdían minutos reales, y de forma **distinta en cada
  /// plataforma**, que es parte de por qué los dos dispositivos no coincidían.
  ///
  /// El criterio correcto no es "el delta es pequeño" sino "el delta es
  /// compatible con el tiempo que pasó de verdad": reproduciendo, la posición
  /// no puede avanzar más rápido que el reloj. Un seek de 0:10 a 3:00 salta
  /// 2:50 en ~200 ms de reloj y sigue rechazándose; un tick tardío avanza
  /// tanto como el reloj y ahora sí se cuenta.
  /// El criterio vive en `naturalListenDelta` (`listen_tracking.dart`), como
  /// función pura, para poder fijarlo con tests de mesa.

  /// Cada cuánto se vuelca a la base el progreso de la escucha en curso
  /// (H-S2).
  ///
  /// Sin esto, la duración real solo se escribía al cambiar de pista o en
  /// `dispose()`. `dispose()` casi nunca llega a ejecutarse: el SO mata el
  /// proceso cuando el usuario desliza la app en Android o cierra la ventana
  /// en Windows. Medido sobre los datos reales de desarrollo, **14 de 20
  /// sesiones terminaban con su última pista congelada en los ~30 s del
  /// umbral**, y 197 de 290 filas históricas quedaron así. Con el volcado
  /// periódico, lo peor que se pierde si el proceso muere son los últimos
  /// [_listenFlushInterval] de escucha.
  static const Duration _listenFlushInterval = Duration(seconds: 15);

  /// Diferencia mínima para que un volcado periódico valga una escritura.
  /// Evita reescribir la misma fila sin que haya cambiado nada apreciable
  /// (por ejemplo con la reproducción pausada).
  static const int _listenFlushMinDeltaMs = 5000;

  SyncoraTrack? _listenTrackedTrack;
  Duration _listenAccumulated = Duration.zero;
  bool _listenRecorded = false;
  Duration? _listenLastPosition;

  /// Momento de reloj del último tick de posición, para contrastar contra él
  /// el avance reportado por el motor (ver `naturalListenDelta`).
  DateTime? _listenLastTickAt;

  /// Volcado periódico del progreso de la escucha en curso ([_listenFlushInterval]).
  Timer? _listenFlushTimer;

  /// Último total ya escrito por un volcado, para no repetir escrituras
  /// idénticas.
  int _listenFlushedMs = 0;

  /// Id de la fila insertada al cruzar el umbral, para corregir después sus
  /// minutos con el tiempo realmente escuchado (ver `_finalizeListenEntry`).
  int? _listenEntryId;

  /// Milisegundos que ya tenía registrados la fila de [_listenEntryId] cuando
  /// se reutilizó (ronda 3, C1). Cero para una fila recién insertada.
  ///
  /// Sin esto, reutilizar una escucha previa **perdería** los minutos ya
  /// contabilizados: `_finalizeListenEntry` escribe el acumulado de ESTA
  /// pasada, que arranca en cero. Con la base sumada, escuchar media canción,
  /// cerrar la app y volver a terminarla acaba dando una sola escucha con los
  /// minutos completos.
  int _listenEntryBaseMs = 0;

  /// Ventana mínima para considerar que una escucha es la continuación de
  /// otra ya registrada, y no una reproducción nueva (C1).
  ///
  /// Se toma el mayor entre la duración de la pista y estos 10 minutos: poner
  /// una sola canción dos veces seguidas a propósito son dos escuchas reales
  /// y deben contar como tales, pero retroceder o retomarla al rato es la
  /// misma. Diez minutos cubren con holgura "salgo de la app y vuelvo" sin
  /// llegar a fusionar escuchas de sesiones realmente distintas.
  static const Duration _listenDedupeWindow = Duration(minutes: 10);

  /// Debe llamarse con la pista que está a punto de empezar a sonar (o que
  /// se reinicia desde el principio), antes de tocar el motor. **Siempre**
  /// reinicia el acumulado incondicionalmente: cada llamada representa un
  /// intento de escucha nuevo (pista distinta, reinicio explícito del
  /// usuario, o una vuelta nueva de la misma pista en un loop), nunca la
  /// continuación de uno anterior. Un reintento de extracción tras un error
  /// (`_retryPolicy`) también pasa por aquí, pero como ningún audio llegó a
  /// sonar en el intento fallido, `_listenAccumulated` ya estaba en cero —
  /// reiniciar es un no-op en ese caso, no una pérdida de progreso real.
  void _beginListenTracking(SyncoraTrack newTrack) {
    // Cierra la escucha anterior antes de empezar otra: es el momento en que
    // se conoce cuánto se escuchó de verdad.
    _finalizeListenEntry();
    _listenTrackedTrack = newTrack;
    _listenAccumulated = Duration.zero;
    _listenRecorded = false;
    _listenLastPosition = null;
    _listenLastTickAt = null;
    _listenEntryId = null;
    _listenEntryBaseMs = 0;
    _listenFlushedMs = 0;
  }

  /// Escribe el progreso de la escucha en curso sin cerrarla (H-S2).
  ///
  /// A diferencia de [_finalizeListenEntry], no limpia `_listenEntryId` ni
  /// dispara la subida a Supabase: solo deja la fila local al día para que un
  /// cierre abrupto del proceso no se lleve por delante los minutos ya
  /// escuchados. `updateListenedDuration` marca la fila como no sincronizada,
  /// así que el siguiente push (al terminar la pista o al arrancar la app)
  /// sube el valor bueno igualmente.
  void _flushListenProgress() {
    final entryId = _listenEntryId;
    final dao = _listeningHistoryDao;
    if (entryId == null || dao == null) return;
    final total = _listenEntryBaseMs + _listenAccumulated.inMilliseconds;
    if ((total - _listenFlushedMs).abs() < _listenFlushMinDeltaMs) return;
    _listenFlushedMs = total;
    unawaited(() async {
      try {
        await dao.updateListenedDuration(entryId, total);
      } catch (e) {
        _log('[Listen] Error volcando el progreso de la escucha: $e');
      }
    }());
  }

  void _startListenFlushTimer() {
    _listenFlushTimer?.cancel();
    _listenFlushTimer = Timer.periodic(_listenFlushInterval, (_) => _flushListenProgress());
  }

  /// Corrige los minutos de la escucha en curso con el total real acumulado.
  ///
  /// La entrada se inserta al cruzar el umbral (≈30s) para que sobreviva a un
  /// cierre de la app, pero ahí solo se conocen esos 30s. Sin este ajuste toda
  /// canción contaba como medio minuto y el total de minutos escuchados salía
  /// muy por debajo de la realidad.
  void _finalizeListenEntry() {
    final entryId = _listenEntryId;
    final dao = _listeningHistoryDao;
    final base = _listenEntryBaseMs;
    _listenFlushTimer?.cancel();
    _listenFlushTimer = null;
    _listenEntryId = null;
    _listenEntryBaseMs = 0;
    _listenFlushedMs = 0;
    if (entryId == null || dao == null) return;
    final total = base + _listenAccumulated.inMilliseconds;
    final write = () async {
      try {
        await dao.updateListenedDuration(entryId, total);
        _onListenRecorded?.call();
      } catch (e) {
        _log('[Listen] Error ajustando la duración escuchada: $e');
      }
    }();
    _pendingListenFinalize = write;
    unawaited(write);
  }

  /// Última escritura de [_finalizeListenEntry], para quien necesite que la
  /// duración real ya esté en Drift antes de seguir (el cierre de sesión sube
  /// el historial justo después de parar el reproductor).
  Future<void>? _pendingListenFinalize;

  /// Suma al acumulado el avance natural de posición reportado por el motor
  /// y dispara el registro en cuanto se cruza el umbral D-16 (≥50% de la
  /// duración o ≥30s, lo que sea menor).
  void _trackListenProgress(AudioEngineState engineState) {
    final track = _listenTrackedTrack;
    if (track == null) {
      _listenLastPosition = null;
      _listenLastTickAt = null;
      return;
    }
    final now = DateTime.now();
    final lastTickAt = _listenLastTickAt;
    _listenLastTickAt = now;

    final newPos = engineState.position;
    final lastPos = _listenLastPosition;
    if (lastPos != null) {
      _listenAccumulated += naturalListenDelta(
        previousPosition: lastPos,
        newPosition: newPos,
        playing: engineState.playing,
        sinceLastTick: lastTickAt == null ? null : now.difference(lastTickAt),
      );
    }
    _listenLastPosition = newPos;

    // Se sigue acumulando DESPUÉS de registrar: `_listenRecorded` solo evita
    // insertar la escucha dos veces, no que se mida el tiempo real. Antes se
    // cortaba aquí y por eso toda pista contaba como ~30s.
    if (!_listenRecorded && _listenAccumulated >= _listenThresholdFor(track)) {
      _listenRecorded = true;
      _recordListenEntry(track, _listenAccumulated);
    }
  }

  /// ¿La escucha anterior de [track] ya estaba **terminada**?
  ///
  /// Es la frontera entre "continuación" y "reproducción nueva a propósito", y
  /// existe para no pisar una decisión de diseño anterior (Fase 7.0): en
  /// repeat-one, **cada vuelta completa cuenta como una escucha propia**, y
  /// hay un test que lo fija. Poner una canción dos veces seguidas queriendo
  /// son dos escuchas reales; retroceder a mitad o retomarla al rato es una
  /// sola.
  ///
  /// El 90% es el mismo criterio informal de "sonó entera" que usa cualquier
  /// reproductor: deja margen para el fundido final y para que el motor no
  /// emita el último tick de posición justo antes de completar.
  ///
  /// Sin duración conocida no se puede decidir, y se prefiere deduplicar: el
  /// error de fusionar dos escuchas es menos visible que el de duplicar una,
  /// que es justo el síntoma que se está corrigiendo.
  bool _previousListenWasComplete(int previousMs, SyncoraTrack track) {
    final duration = track.duration ?? Duration.zero;
    if (duration <= Duration.zero) return false;
    return previousMs >= duration.inMilliseconds * 0.9;
  }

  /// Ventana de deduplicación para [track]: el mayor entre su propia duración
  /// y [_listenDedupeWindow]. Una canción larga necesita una ventana al menos
  /// tan larga como ella para que "escuchar el final tras volver a la app"
  /// siga contando como la misma escucha.
  Duration _dedupeWindowFor(SyncoraTrack track) {
    final duration = track.duration ?? Duration.zero;
    return duration > _listenDedupeWindow ? duration : _listenDedupeWindow;
  }

  Duration _listenThresholdFor(SyncoraTrack track) {
    const absoluteMin = Duration(seconds: 30);
    final duration = track.duration ?? Duration.zero;
    if (duration <= Duration.zero) return absoluteMin;
    final half = Duration(milliseconds: duration.inMilliseconds ~/ 2);
    return half < absoluteMin ? half : absoluteMin;
  }

  Future<void> _recordListenEntry(SyncoraTrack track, Duration accumulated) async {
    final dao = _listeningHistoryDao;
    if (dao == null) return;
    try {
      // C1 (H-R3-5): si esta pista ya tiene una escucha reciente, esto es su
      // continuación (el usuario retrocedió, o partió la canción entre dos
      // sesiones de la app), no una reproducción nueva. Se reutiliza la fila
      // en vez de insertar otra: antes cada arranque que cruzaba el umbral
      // creaba una fila propia, que es por lo que aparecían canciones dos
      // veces en el historial.
      final windowStart = DateTime.now().subtract(_dedupeWindowFor(track));
      final previous = await dao.findRecentEntryForTrack(track.deezerId, windowStart);

      // Entre el disparo y esta línea hubo un `await`, y en ese hueco el
      // usuario puede haber cambiado de pista. Si eso pasó, asignar
      // `_listenEntryId` apuntaría la escucha EN CURSO a la fila de la pista
      // ANTERIOR, y el tiempo de la nueva se sumaría en la vieja.
      if (!identical(_listenTrackedTrack, track)) return;

      if (previous != null && !_previousListenWasComplete(previous.durationListenedMs, track)) {
        _listenEntryId = previous.id;
        _listenEntryBaseMs = previous.durationListenedMs;
        _listenFlushedMs = _listenEntryBaseMs + accumulated.inMilliseconds;
        _startListenFlushTimer();
        await dao.updateListenedDuration(
          previous.id,
          _listenEntryBaseMs + accumulated.inMilliseconds,
        );
        _log('[Listen] Escucha continuada (fila ${previous.id}) en vez de una entrada nueva.');
        try {
          _onListenRecorded?.call();
        } catch (e) {
          _log('[Listen] Error disparando sync de historial: $e');
        }
        return;
      }

      final insertedId = await dao.recordEntry(
        trackId: track.deezerId,
        artistId: track.artistId ?? 0,
        albumId: track.albumId ?? 0,
        durationListenedMs: accumulated.inMilliseconds,
        // Fase 7.0.3: el género no viene en el flujo normal de reproducción
        // (ni /search ni /artist/{id}/top de Deezer lo traen en DeezerTrack;
        // solo /album/{id} lo trae, y llamarlo por cada escucha sería una
        // petición extra cara y sin caché por cada canción reproducida). Se
        // propaga tal cual venga ya en la pista (hoy, en la práctica, casi
        // siempre null) en vez de forzar esa llamada — deja NULL explícito
        // y el camino abierto para cuando exista una fuente barata.
        genre: track.genre,
      );
      // Mismo motivo que arriba: `recordEntry` es otro `await`.
      if (!identical(_listenTrackedTrack, track)) return;

      _listenEntryId = insertedId;
      // H-S2: a partir de aquí la fila existe, así que el progreso puede
      // volcarse periódicamente sin esperar a que termine la pista.
      _listenFlushedMs = accumulated.inMilliseconds;
      _startListenFlushTimer();
      // Sin esto, la escucha quedaba solo en Drift hasta el siguiente arranque
      // o hasta que el usuario abriera Estadísticas EN ESE MISMO dispositivo:
      // por eso el PC no veía lo escuchado en el celular. Fire-and-forget y con
      // su propio try/catch — un fallo de red nunca debe afectar la
      // reproducción.
      try {
        _onListenRecorded?.call();
      } catch (e) {
        _log('[Listen] Error disparando sync de historial: $e');
      }
    } catch (e) {
      _log('[Listen] Error registrando escucha en el historial: $e');
    }
  }

  // ----------------------------------------------------------------------
  // Precarga de la siguiente pista (ronda 8, H-R8-3)
  // ----------------------------------------------------------------------
  //
  // Sin esto, cada cambio de pista por streaming hacía la búsqueda y la
  // extracción completas (2-3 s, más en datos móviles) con el reproductor en
  // silencio. Se lanza solo en los últimos [_prefetchLeadTime] de la pista:
  // el isolate atiende de una en una, así que precargar antes haría esperar a
  // un "siguiente" del usuario detrás de una extracción que quizá no se use.
  // Va por el mismo carril de streaming, así que una petición real nunca
  // queda detrás de más de una precarga.

  static const Duration _prefetchLeadTime = Duration(seconds: 30);

  /// Las URLs de YouTube caducan en horas y van atadas a la IP; con media
  /// hora de margen se evita reusar una de otra red.
  static const Duration _prefetchMaxAge = Duration(minutes: 30);

  ({String trackId, Future<ExtractionResult> result, DateTime startedAt})? _prefetch;

  void _maybePrefetchNext(AudioEngineState engineState) {
    if (!engineState.playing || engineState.duration <= Duration.zero) return;
    if (_state.repeatMode == SyncoraRepeatMode.one) return;
    final remaining = engineState.duration - engineState.position;
    if (remaining > _prefetchLeadTime || remaining <= Duration.zero) return;
    final next = _peekNext()?.$1;
    if (next == null) return;
    final existing = _prefetch;
    if (existing != null && existing.trackId == next.id) return;
    if (_isConnectedGetter?.call() == false) return;
    if (_state.unavailableTrackIds.contains(next.id)) return;

    _prefetch = (trackId: next.id, result: _prefetchTrack(next), startedAt: DateTime.now());
  }

  Future<ExtractionResult> _prefetchTrack(SyncoraTrack track) async {
    final requestId = 'prefetch_${track.id}';
    final trackDeezerId = int.tryParse(track.id) ?? track.id.hashCode.abs();
    if (_downloadedTrackDao != null && trackDeezerId > 0) {
      try {
        final downloaded = await _downloadedTrackDao.getByTrackId(trackDeezerId);
        if (downloaded != null && downloaded.downloadState == 2) {
          return ExtractionFailure(requestId: requestId, error: ExtractionError.cancelled);
        }
      } catch (_) {}
    }
    _log('[Prefetch] Precargando la siguiente: ${track.title}');
    try {
      return await _extractionService.extractUrl(
        _extractionTargetId(track),
        trackTitle: track.title,
        trackArtist: track.artist,
        durationSeconds: track.duration?.inSeconds,
        priority: ExtractionPriority.streaming,
      );
    } catch (e) {
      return ExtractionFailure(requestId: requestId, error: ExtractionError.unknownError, message: '$e');
    }
  }

  /// La precarga de [track], si la hay y no caducó. Se consume: una URL se
  /// usa una sola vez.
  Future<ExtractionResult>? _takePrefetch(SyncoraTrack track) {
    final p = _prefetch;
    if (p == null || p.trackId != track.id) return null;
    _prefetch = null;
    if (DateTime.now().difference(p.startedAt) > _prefetchMaxAge) return null;
    return p.result;
  }

  String _extractionTargetId(SyncoraTrack track) =>
      (track.youtubeVideoId != null && track.youtubeVideoId!.isNotEmpty) ? track.youtubeVideoId! : track.id;

  // ----------------------------------------------------------------------
  // Radio / cola infinita (Fase 7.B, D-10 — sin IA, solo Deezer)
  // ----------------------------------------------------------------------

  /// Revisa si corresponde generar un lote de radio y, si es así, lo dispara
  /// en segundo plano (nunca con `await` desde aquí — el llamador no debe
  /// bloquearse). No-op si no hay [_radioService] inyectado, si el toggle de
  /// Configuración está desactivado, si ya hay un fetch en curso, si
  /// `autoQueue` todavía tiene más de [_radioTriggerThreshold] pistas, o si
  /// no hay conexión (revisión: bug #5 — evita 5 peticiones condenadas de
  /// antemano en cada cambio de pista mientras el usuario está offline).
  void _maybeFetchRadio({bool force = false}) {
    final service = _radioService;
    if (service == null) return;
    if (!force && _isFetchingRadio) return;
    if (!(_radioEnabledGetter?.call() ?? true)) return;
    if (!force && _state.autoQueue.length > _radioTriggerThreshold) return;
    if (_isConnectedGetter?.call() == false) return;

    _isFetchingRadio = true;
    final myFetch = ++_radioFetchGeneration;
    // Snapshot de la "sesión de contexto" en el momento del disparo (ver
    // _fetchRadioBatch): si el usuario cambia de contexto antes de que
    // resuelva, el resultado se descarta en silencio para no anexar un lote
    // que ya no corresponde. Revisión (bug #1): NO se usa `activeContextId`
    // para esto — la mayoría de los `setQueue()` de la app (búsqueda,
    // inicio, artista, track_tile) lo pasan en `null`, así que comparar
    // `activeContextId` no detectaba nada en el caso común (`null != null`
    // siempre es falso). `_contextGeneration` sí cambia en cada `setQueue()`
    // tenga o no `activeContextId`.
    final requestGeneration = _contextGeneration;
    final contextTracks = _state.originalContextTracks;
    final excludeIds = <String>{
      ..._state.manualQueue.map((t) => t.id),
      ..._state.autoQueue.map((t) => t.id),
      ..._state.originalContextTracks.map((t) => t.id),
      // Revisión (bug #2): faltaba el historial — sin esto la radio podía
      // reofrecer una pista que el usuario ya escuchó y dejó atrás.
      ..._state.history.map((h) => h.track.id),
      if (_state.currentTrack != null) _state.currentTrack!.id,
    };

    unawaited(_fetchRadioBatch(
      service: service,
      contextTracks: contextTracks,
      excludeIds: excludeIds,
      requestGeneration: requestGeneration,
      fetchGeneration: myFetch,
    ));
  }

  /// Genera el lote de radio con I/O real y lo anexa al final de
  /// `autoQueue` (nunca toca `manualQueue`, nunca interrumpe la
  /// reproducción). Un fallo de red aquí nunca debe afectar la reproducción
  /// en curso — se registra con `_log(...)` y no se relanza.
  Future<void> _fetchRadioBatch({
    required RadioService service,
    required List<SyncoraTrack> contextTracks,
    required Set<String> excludeIds,
    required int requestGeneration,
    required int fetchGeneration,
  }) async {
    try {
      // Primer intento excluyendo además lo ya sugerido en esta sesión, para
      // que regenerar traiga de verdad algo distinto.
      final memory = Set<String>.from(_recentRadioSuggestions);
      var batch = await service.generateBatch(
        contextTracks: contextTracks,
        excludeIds: memory.isEmpty ? excludeIds : {...excludeIds, ...memory},
      );
      if (_disposed) return;
      // El reintento solo tiene sentido si la memoria pudo haber recortado
      // algo: sin ella, un lote vacío es sencillamente un lote vacío y pedirlo
      // otra vez sería una petición tirada a la basura.
      if (batch.isEmpty && memory.isNotEmpty) {
        // El pozo de sugerencias nuevas se agotó. Preferir repetir antes que
        // dejar la cola vacía: la memoria de sugerencias es una preferencia
        // de variedad, no una restricción dura.
        _log('[Radio] Sin sugerencias nuevas: se reintenta permitiendo repetir.');
        batch = await service.generateBatch(
          contextTracks: contextTracks,
          excludeIds: excludeIds,
        );
        if (_disposed) return;
      }
      if (batch.isEmpty) return;

      // Condición de carrera del modelo de cola dual: si por el tiempo que
      // tardó el fetch el usuario ya arrancó una sesión de contexto nueva
      // (otro setQueue(), con o sin activeContextId), este lote ya no
      // corresponde a la petición que lo originó — se descarta en silencio.
      // Avanzar dentro del MISMO contexto (siguiente pista de la misma
      // playlist, _advance()/_retreat()/playFromQueue()) NO incrementa
      // _contextGeneration, así que el lote sigue siendo válido en ese caso.
      if (_contextGeneration != requestGeneration) {
        _log('[Radio] Lote descartado: el usuario ya inició una sesión de contexto nueva.');
        return;
      }

      _rememberRadioSuggestions(batch.map((t) => t.id));
      final updatedAuto = List<SyncoraTrack>.from(_state.autoQueue)..addAll(batch);
      _state = _state.copyWith(autoQueue: List.unmodifiable(updatedAuto));
      _log('[Radio] ${batch.length} pistas de radio añadidas a la cola automática.');
      _notify();
      _saveSession();
    } catch (e) {
      _log('[Radio] Error generando lote de radio: $e');
    } finally {
      // Solo libera la bandera quien sigue siendo el fetch vigente: un lote
      // viejo que resuelve tarde no debe abrirle la puerta a otro mientras el
      // forzado sigue en marcha.
      if (_radioFetchGeneration == fetchGeneration) _isFetchingRadio = false;
    }
  }

  // ----------------------------------------------------------------------
  // Crossfade PREVENTIVO (Fase 7.D, rediseño post-revisión de código)
  // ----------------------------------------------------------------------
  //
  // El diseño original solo podía disparar un crossfade si el usuario
  // saltaba a mano ("siguiente") mientras la pista actual seguía sonando —
  // nunca en el flujo natural de una playlist, que es el caso de uso
  // principal (dejar sonar un álbum completo). Causa raíz: la condición
  // "el motor está reproduciendo algo" se evaluaba DESPUÉS de que la pista
  // llegara a su fin natural (`_onComplete()` → `skipToNext()` →
  // `_playCurrentInternal()`), momento en el que el motor ya reporta
  // `playing: false` y, aunque no lo reportara, ya no queda audio de la
  // pista saliente que desvanecer — un crossfade real tiene que EMPEZAR
  // antes del final, no reaccionar después.
  //
  // Esto se resuelve monitoreando la posición en cada tick de
  // `_onEngineState` (`_maybeCrossfadeProactively`) y disparando la
  // transición en cuanto el tiempo restante de la pista actual cae por
  // debajo de la duración configurada — sin esperar a que el usuario haga
  // nada. El camino de skip MANUAL (usuario toca "siguiente" con tiempo de
  // sobra) sigue funcionando exactamente igual que antes, en
  // `_playCurrentInternal`, con la duración configurada completa.

  /// Revisa en cada tick de posición si corresponde disparar un crossfade
  /// PREVENTIVO: la pista actual es local (Pitfall #17), hay crossfade
  /// configurado (> 0), el motor está reproduciendo, y el tiempo restante
  /// de la pista actual ya cayó por debajo (o igual) de esa duración.
  void _maybeCrossfadeProactively(AudioEngineState engineState) {
    final current = _state.currentTrack;
    if (current == null) return;
    // Guard sincrónico primero que nada: mientras haya un crossfade en
    // vuelo, los ticks que llegan no son confiables como "tiempo restante de
    // la pista actual" (pueden venir del motor saliente, o del entrante con
    // una posición vieja todavía sin actualizar) — ver docstring de
    // [_isCrossfading].
    if (_isCrossfading) return;
    // Una transición iniciada por el usuario (o por la cascada de error) ya
    // está decidiendo qué suena a continuación: no arrancar un crossfade
    // preventivo en paralelo con ella.
    if (_isTransitioning) return;
    if (_crossfadeAttemptedForTrackId == current.id) return; // ya se intentó para esta pista
    if (!_currentPlaybackIsLocal) return; // Pitfall #17: nunca desde streaming
    if (!engineState.playing) return;
    // Con repeat-one la pista se vuelve a reproducir entera (`_onComplete`):
    // avanzar de cola con un crossfade preventivo rompería ese modo.
    if (_state.repeatMode == SyncoraRepeatMode.one) return;

    final crossfadeDuration = _crossfadeDurationGetter?.call() ?? Duration.zero;
    if (crossfadeDuration <= Duration.zero) return; // setting "off"
    if (engineState.duration <= Duration.zero) return; // duración aún desconocida

    final remaining = engineState.duration - engineState.position;
    if (remaining > crossfadeDuration || remaining <= Duration.zero) return;

    final peeked = _peekNext();
    if (peeked == null) return;
    final (nextTrack, nextOrigin) = peeked;

    // Síncrono, ANTES de cualquier `await`: evita que el próximo tick de
    // posición (que puede llegar antes de que resuelva el chequeo async de
    // descarga de abajo) dispare un segundo intento en paralelo para la
    // MISMA pista.
    _crossfadeAttemptedForTrackId = current.id;
    _isCrossfading = true;
    final fadeGen = ++_crossfadeGeneration;

    // La duración real del fade es el mínimo entre la configurada y lo que
    // en verdad queda de la pista saliente en este instante — así el fade
    // termina justo cuando la pista vieja habría terminado de forma
    // natural, sin que el motor saliente llegue a su propio EOF a mitad
    // del fade (lo que dispararía una completion espuria).
    final actualFadeDuration = remaining < crossfadeDuration ? remaining : crossfadeDuration;

    unawaited(_runProactiveCrossfade(current.id, nextTrack, nextOrigin, actualFadeDuration, fadeGen));
  }

  /// Libera [_isCrossfading] solo si [fadeGen] sigue siendo la generación
  /// vigente — ver docstring de [_crossfadeGeneration].
  void _releaseCrossfadeGuard(int fadeGen) {
    if (_disposed) return;
    if (fadeGen != _crossfadeGeneration) return;
    _isCrossfading = false;
  }

  /// Invalida cualquier crossfade en curso (y su liberación diferida del
  /// guard) porque otra cosa acaba de tomar el control de qué suena: un skip
  /// manual, `playFromQueue`, `setQueue`, la cascada de auto-skip, etc.
  void _abandonCrossfadeGuard() {
    _crossfadeGeneration++;
    _isCrossfading = false;
  }

  /// Ejecuta el intento de crossfade preventivo ya decidido por
  /// [_maybeCrossfadeProactively]: verifica que la pista siguiente esté
  /// descargada localmente (guard 7.D.4, mismo chequeo al
  /// `DownloadedTrackDao` que usa `_playCurrentInternal`) y, si lo está,
  /// confirma el avance en el estado y dispara la transición real en el
  /// motor.
  Future<void> _runProactiveCrossfade(
    String triggeringTrackId,
    SyncoraTrack nextTrack,
    QueueOrigin nextOrigin,
    Duration fadeDuration,
    int fadeGen,
  ) async {
    // Se pone en `true` solo cuando el motor ya se comprometió con la
    // transición: a partir de ahí el guard NO se libera de inmediato sino
    // recién cuando el ramp de volumen debería haber terminado (ver más
    // abajo). En cualquier otro camino de salida (siguiente no descargada,
    // intento obsoleto, excepción antes de llamar al motor) se libera ya
    // mismo — si no, un solo intento fallido dejaría el crossfade preventivo
    // apagado para el resto de la sesión.
    var engineHandoffStarted = false;
    // Mismo punto de disparo de radio/cola infinita (Fase 7.B) que
    // `playCurrent()` — este camino también consume de `autoQueue` (vía
    // `_commitAdvanceTo`) si termina avanzando, así que debe revisar igual
    // si corresponde rellenarla. `finally` para cubrir todos los caminos de
    // retorno (siguiente no descargada, intento obsoleto, éxito).
    try {
      final trackDeezerId = int.tryParse(nextTrack.id) ?? nextTrack.id.hashCode.abs();
      DownloadedTrack? downloaded;
      if (_downloadedTrackDao != null && trackDeezerId > 0) {
        try {
          downloaded = await _downloadedTrackDao.getByTrackId(trackDeezerId);
        } catch (e) {
          _log('[Crossfade] Error verificando descarga local de la siguiente pista: $e');
        }
      }

      // Si mientras se resolvía el chequeo de descarga la pista actual ya
      // cambió por otra vía (skip manual, error del motor, etc.), este
      // intento quedó obsoleto — no debe pisar lo que sea que esté sonando
      // ahora.
      if (_state.currentTrack?.id != triggeringTrackId) return;

      final nextIsLocal =
          downloaded != null && downloaded.downloadState == 2 && downloaded.localAudioPath.isNotEmpty;
      if (!nextIsLocal) return; // 7.D.4: sin descarga no hay crossfade

      // Confirma el avance en el estado (por id, no por posición — pueden
      // haber pasado varios ticks desde el peek original si el chequeo de
      // descarga tardó) y dispara la transición real. `crossfadeToLocalSource`
      // ya resuelve rápido (el swap interno del motor ocurre de inmediato al
      // arrancar el fade, no al terminar el ramp de volumen), así que esto
      // no bloquea al usuario por toda la duración del fade.
      _commitAdvanceTo(nextTrack, nextOrigin);
      _beginListenTracking(nextTrack);
      _onPlaybackStartedSuccessfully();
      _currentPlaybackIsLocal = true;
      _notify();
      _saveSession();

      final localPath = downloaded.localAudioPath;
      _log('[Crossfade] Preventivo (${fadeDuration.inMilliseconds}ms) hacia pista local: $localPath');
      engineHandoffStarted = true;
      try {
        await _engine.crossfadeToLocalSource(localPath, fadeDuration);
      } catch (e) {
        // Si el motor falló, no hay ningún ramp corriendo que esperar: el
        // swap interno ocurre DESPUÉS de cargar y arrancar el entrante, así
        // que el que sigue sonando es el saliente y su EOF natural (a
        // segundos de acá) es lo único que puede reanudar la reproducción.
        // Diferir la liberación del guard se comería justo esa completion y
        // dejaría el reproductor mudo.
        _releaseCrossfadeGuard(fadeGen);
        _log('[Crossfade] Falló el crossfade preventivo hacia $localPath: $e');
        return;
      }
      unawaited(
        Future<void>.delayed(fadeDuration + _crossfadeSettleMargin)
            .then((_) => _releaseCrossfadeGuard(fadeGen)),
      );
      _saveSession();
    } finally {
      if (!engineHandoffStarted) _releaseCrossfadeGuard(fadeGen);
      _maybeFetchRadio();
    }
  }

  /// Núcleo: resuelve la URL de la pista actual o carga el archivo local si está descargado.
  ///
  /// Punto de disparo de radio/cola infinita (Fase 7.B): al final de este
  /// método (vía `finally`, para cubrir TODOS sus caminos de retorno —
  /// descarga local, error de extracción, éxito) se revisa si `autoQueue`
  /// quedó en `_radioTriggerThreshold` pistas o menos y, si es así, se
  /// dispara `_maybeFetchRadio()` SIN esperarlo: nunca debe bloquear la
  /// reproducción en curso.
  ///
  /// [allowCrossfade] solo lo pasa el avance natural (fin de pista). Ronda 5
  /// (H-R5-1): el crossfade es para cuando la música fluye sola; con
  /// "siguiente", "anterior" o al elegir otra canción el cambio es inmediato.
  Future<void> playCurrent({bool allowCrossfade = false}) async {
    final track = _state.currentTrack;
    if (track == null) return;

    try {
      await _playCurrentInternal(track, allowCrossfade: allowCrossfade);
    } finally {
      _maybeFetchRadio();
    }
  }

  Future<void> _playCurrentInternal(SyncoraTrack track, {bool allowCrossfade = false}) async {
    final myGeneration = ++_playGeneration;
    // Ronda 8 (H-R8-2): arrancar una pista es volver a reproducir. Antes solo
    // `play()` limpiaba la pausa del usuario; tras pausar y elegir otra
    // canción (o "siguiente"), su fin se tomaba por la completion espuria de
    // `_onComplete` y la reproducción se quedaba al final de esa canción.
    _lastPauseWasUserInitiated = false;
    _pausedAfterEngineError = false;
    // H-R3-2: la ventana se abre ANTES del `stop()` del motor, que es
    // exactamente el punto donde se emitía `idle` y `audio_service` soltaba
    // el foreground service. Ver [_preparingPlaybackGeneration].
    _preparingPlaybackGeneration = myGeneration;
    // H-R5-3: la UI también ve la ventana (spinner desde el primer momento).
    if (!_state.isPreparing) {
      _state = _state.copyWith(isPreparing: true);
      _notify();
    }
    try {
      await _playCurrentGuarded(track, myGeneration, allowCrossfade: allowCrossfade);
    } finally {
      // Solo cierra la ventana quien la abrió: una llamada reentrante
      // (reintento de extracción, cascada de auto-skip) tiene una
      // generación más nueva y es ella la que manda ahora.
      if (_preparingPlaybackGeneration == myGeneration) {
        _preparingPlaybackGeneration = null;
        _state = _state.copyWith(isPreparing: false);
        // Republica el estado ya sin la ventana abierta. Sin esto, un fallo
        // de carga (`_failPlaybackLoad`, que notifica DENTRO del try) dejaba
        // al adaptador del SO con el último `idle` traducido a `loading`, y
        // la notificación se quedaba girando.
        _notify();
      }
    }
  }

  /// Carga una fuente en el motor concediendo **un** reintento inmediato si
  /// la primera llamada lanza (ronda 3, A3).
  ///
  /// El síntoma que corrige: *"Error 'No se pudo iniciar X' en algunas
  /// canciones; ponerla de nuevo o dar next lo soluciona"*. Si volver a
  /// pulsar arregla el problema, un reintento automático hace exactamente lo
  /// mismo sin que el usuario tenga que enterarse.
  ///
  /// Dos restricciones deliberadas:
  /// - **Un solo reintento**, en el mismo y único camino de reproducción del
  ///   controlador. Nada de vigilantes en segundo plano: eso ya rompió el
  ///   skip una vez (§2.1 de `correcciones_qa_post_fase_7.md`).
  /// - **Un `TimeoutException` NO se reintenta.** Un timeout significa que
  ///   el future de carga sigue pendiente dentro del motor; volver a
  ///   llamarlo dejaría dos cargas pisándose sobre la misma instancia
  ///   (y en Android el wrapper de crossfade gestiona dos). Se propaga tal
  ///   cual para que lo atienda `_failPlaybackLoad`.
  Future<void> _loadSourceWithOneRetry(
    Future<void> Function() load, {
    required bool Function() isStale,
  }) async {
    try {
      await load().timeout(_engineLoadTimeout);
      return;
    } on TimeoutException {
      rethrow;
    } catch (e) {
      if (isStale()) rethrow;
      _log('[Play] La carga en el motor falló ($e). Un reintento.');
    }
    // La primera llamada lanzó (no quedó pendiente), así que el motor está
    // libre: se puede dejar en un estado conocido antes de reintentar.
    await _engine.stop();
    if (isStale()) return;
    await load().timeout(_engineLoadTimeout);
  }

  /// Posición de sesión restaurada que corresponde a [track], y la consume.
  ///
  /// Ronda 4 (H-R4-1): antes se aplicaba a cualquier pista que arrancara
  /// primero. Al reabrir la app y pulsar "siguiente" sin haber reproducido la
  /// pista restaurada, la nueva empezaba en el segundo donde iba la anterior.
  /// Se consume igual aunque no coincida: la posición solo tiene sentido para
  /// la primera pista que suena tras restaurar.
  Duration? _takeRestoredPositionFor(SyncoraTrack track) {
    final seconds = _restoredPositionSeconds;
    final owner = _restoredPositionTrackId;
    _restoredPositionSeconds = null;
    _restoredPositionTrackId = null;
    if (seconds == null || seconds <= 0 || owner != track.id) return null;
    return Duration(seconds: seconds);
  }

  /// Carga una URL de streaming con **un** reintento que usa una URL nueva
  /// (ronda 4, H-R4-3).
  ///
  /// El reintento de [_loadSourceWithOneRetry] volvía a cargar la misma URL.
  /// Cuando lo que falla es la URL (caducada, o atada a la IP/red de otro
  /// momento, típico al reabrir la app), el reintento fallaba igual y el
  /// usuario veía "No se pudo iniciar". Sigue siendo un único reintento
  /// (Pitfall #11), pero ahora con una extracción fresca. Ronda 18: si YouTube
  /// rechaza también esa, un último intento con la sesión de YouTube renovada.
  Future<void> _loadStreamWithFreshRetry(
    SyncoraTrack track,
    String streamUrl,
    Map<String, String> headers,
    Duration? initialPos, {
    required bool Function() isStale,
  }) async {
    try {
      await _engine
          .setUrl(streamUrl, headers: headers, initialPosition: initialPos)
          .timeout(_engineLoadTimeout);
      return;
    } on TimeoutException {
      rethrow;
    } catch (e) {
      if (isStale()) rethrow;
      _log('[Play] La carga en el motor falló ($e). Reintento con una URL nueva.');
    }
    try {
      await _loadFreshUrl(track, initialPos, isStale: isStale);
      return;
    } on TimeoutException {
      rethrow;
    } catch (e) {
      if (isStale() || !looksRejectedByYoutube(e) || !_mayRenewYoutubeSession()) rethrow;
      _log('[Play] YouTube también rechazó la URL nueva ($e). Se renueva la sesión y se reintenta.');
    }
    // Ronda 18: YouTube marca algunas sesiones y responde 403 a todas sus
    // URLs. La URL nueva salía de la misma sesión, así que fallaba igual hasta
    // reiniciar la app. El isolate atiende en orden: la renovación se aplica
    // antes que la extracción que sigue.
    _extractionService.resetEngine();
    await _loadFreshUrl(track, initialPos, isStale: isStale);
  }

  /// Extrae otra URL para [track] y la carga en el motor.
  Future<void> _loadFreshUrl(
    SyncoraTrack track,
    Duration? initialPos, {
    required bool Function() isStale,
  }) async {
    await _engine.stop();
    if (isStale()) return;
    final targetId = (track.youtubeVideoId != null && track.youtubeVideoId!.isNotEmpty)
        ? track.youtubeVideoId!
        : track.id;
    final fresh = await _extractionService.extractUrl(
      targetId,
      trackTitle: track.title,
      trackArtist: track.artist,
      durationSeconds: track.duration?.inSeconds,
      priority: ExtractionPriority.streaming,
    );
    if (isStale()) return;
    if (fresh is! ExtractionSuccess) {
      throw StateError('No se pudo obtener una URL nueva para reintentar.');
    }
    await _engine
        .setUrl(fresh.streamUrl, headers: fresh.headers, initialPosition: initialPos)
        .timeout(_engineLoadTimeout);
  }

  DateTime? _lastYoutubeSessionRenewal;

  /// Como mucho una renovación por minuto (el mismo tope que ante "not a
  /// bot"): crear sesiones seguidas hace que YouTube marque también la IP.
  bool _mayRenewYoutubeSession() {
    final now = DateTime.now();
    final last = _lastYoutubeSessionRenewal;
    if (last != null && now.difference(last) < YoutubeSessionRefresher.defaultCooldown) return false;
    _lastYoutubeSessionRenewal = now;
    return true;
  }

  /// `true` si el motor no pudo abrir la URL porque YouTube la rechazó. mpv
  /// da el código (`HTTP 403`); ExoPlayer solo dice "Source error", que
  /// también cubre la red: renovar de más ahí cuesta una petición por minuto.
  @visibleForTesting
  static bool looksRejectedByYoutube(Object error) {
    final text = error.toString();
    return text.contains('403') || text.contains('Source error');
  }

  Future<void> _playCurrentGuarded(SyncoraTrack track, int myGeneration, {bool allowCrossfade = false}) async {
    _beginListenTracking(track);

    bool isStale() => myGeneration != _playGeneration;

    // Este camino (skip manual, playFromQueue, setQueue, reintentos, cascada
    // de auto-skip) toma el control de qué suena: cualquier crossfade
    // preventivo anterior deja de ser dueño del guard, así el usuario nunca
    // queda con el crossfade preventivo bloqueado por una transición vieja.
    _abandonCrossfadeGuard();

    final crossfadeDuration = _crossfadeDurationGetter?.call() ?? Duration.zero;
    final previousPlaybackWasLocal = _currentPlaybackIsLocal;
    final wasEnginePlaying = _state.engine.playing;
    // Revisión de código: resetear explícitamente al principio de CADA
    // intento de reproducción, no solo actualizarlo en los caminos de
    // éxito de más abajo — si este intento falla o cae en un camino que no
    // lo toca explícitamente (ej. ExtractionFailure), no debe quedar con
    // el valor de una pista N-2 que ya no representa lo que el motor está
    // haciendo ahora.
    _currentPlaybackIsLocal = false;

    final trackDeezerId = int.tryParse(track.id) ?? track.id.hashCode.abs();

    // 1. Verificar si existe descarga local (state == 2) — se resuelve ANTES
    // del stop()/micro fade-out incondicional para poder decidir si
    // corresponde crossfade (condición 2: la pista NUEVA está descargada).
    DownloadedTrack? downloaded;
    if (_downloadedTrackDao != null && trackDeezerId > 0) {
      try {
        downloaded = await _downloadedTrackDao.getByTrackId(trackDeezerId);
      } catch (e) {
        _log('[Play] Error verificando descarga local: $e');
      }
    }
    if (isStale()) return;

    final newTrackIsLocal =
        downloaded != null && downloaded.downloadState == 2 && downloaded.localAudioPath.isNotEmpty;

    // Fase 7.D (crossfade): las 4 condiciones para cruzar (ver docstring de
    // `_maybeCrossfadeProactively`). Si no se cumplen, se detiene el motor
    // previo con micro fade-out para evitar clics/pops.
    final useCrossfade = allowCrossfade &&
        crossfadeDuration > Duration.zero &&
        newTrackIsLocal &&
        previousPlaybackWasLocal &&
        wasEnginePlaying;

    if (!useCrossfade) {
      await _microFadeOut();
      await _engine.stop();
    }

    // 2. Pista descargada localmente: cargar directo, sin pasar por el ExtractionIsolate
    if (newTrackIsLocal) {
      final localPath = downloaded.localAudioPath;
      _onPlaybackStartedSuccessfully();
      _currentPlaybackIsLocal = true;

      final initialPos = _takeRestoredPositionFor(track);

      try {
        if (useCrossfade) {
          _log('[Play] Crossfade a descarga local: $localPath (${crossfadeDuration.inSeconds}s)');
          // Revisión de la ronda 3 (P1): este camino era el único de
          // `_playCurrentGuarded` sin techo de espera. `crossfadeToLocalSource`
          // espera por dentro a `setLocalSource` + `play()` del motor entrante
          // sin timeout propio, así que una carga nativa colgada dejaba este
          // método sin retornar nunca — y con él, el `finally` que cierra la
          // ventana de `_preparingPlaybackGeneration` (que se documenta como
          // "acotada por `_engineLoadTimeout`": sin esto, ahí no lo estaba).
          // Al vencer, lo recoge el mismo `catch` de abajo que el resto de
          // fallos de carga.
          await _engine
              .crossfadeToLocalSource(localPath, crossfadeDuration)
              .timeout(_engineLoadTimeout);
        } else {
          _log('[Play] Pista local descargada encontrada: $localPath. Cargando sin pasar por ExtractionIsolate.');
          await _loadSourceWithOneRetry(
            () => _engine.setLocalSource(localPath, initialPosition: initialPos),
            isStale: isStale,
          );
          _log('[Play] Fuente local cargada por el motor.');

          if (initialPos != null) {
            await _engine.seek(initialPos);
          }

          await _engine.play();
        }
      } catch (e) {
        // H-R5-2: el usuario ya pasó a otra pista y esa carga interrumpió
        // esta; no es un fallo que mostrar.
        if (isStale()) return;
        // Mismo motivo que en el camino de streaming: sin esto el estado se
        // quedaba en `loading` y el spinner no se apagaba nunca.
        _failPlaybackLoad(track, e);
        return;
      }
      _saveSession();
      return;
    }

    // 3. Sin descarga local: verificar conectividad a internet
    final isConnected = _isConnectedGetter?.call() ?? true;
    if (!isConnected) {
      _log('[Play] Sin conexión y la canción no está descargada: ejecutando salto silencioso.');
      await _skipSilently();
      return;
    }

    // 4. Flujo normal de extracción de YouTube
    final targetId = _extractionTargetId(track);

    // H-R8-3: la precarga (aunque siga en curso) ahorra la espera. Si falló,
    // se extrae de nuevo como siempre: así los errores siguen el camino de
    // siempre (reintentos, auto-skip, avisos).
    final prefetched = _takePrefetch(track);
    final prefetchedResult = prefetched == null ? null : await prefetched;
    if (isStale()) return;
    final ExtractionResult result;
    if (prefetchedResult is ExtractionSuccess) {
      _log('[Play] Usando la extracción precargada para ${track.title}');
      result = prefetchedResult;
    } else {
      _log('[Play] Resolviendo extracción de YouTube para ${track.title} ($targetId)');
      result = await _extractionService.extractUrl(
        targetId,
        trackTitle: track.title,
        trackArtist: track.artist,
        durationSeconds: track.duration?.inSeconds,
        priority: ExtractionPriority.streaming,
      );
    }

    if (isStale()) {
      _log('[Play] Resultado de extracción descartado (ya no es la pista activa): ${track.title}');
      return;
    }

    switch (result) {
      case ExtractionSuccess(:final streamUrl, :final headers):
        _log('[Play] URL resuelta, cargando en el motor...');
        _retryPolicy.reset(track.id); // extracción exitosa: resetear contador
        _onPlaybackStartedSuccessfully();
        // Fase 7.D (condición 3 del crossfade): esta pista arranca desde
        // streaming, no desde descarga local — la próxima vez que se llegue
        // aquí para la SIGUIENTE pista, este flag debe reflejar que la
        // actual no califica como origen local para un crossfade.
        _currentPlaybackIsLocal = false;
        try {
          final initialPos = _takeRestoredPositionFor(track);

          // Los tres logs de este bloque son deliberados: son el dato que
          // discrimina el fallo de "la cancion se queda cargando en el primer
          // intento". Si en el proximo caso aparece "URL resuelta" pero NO
          // "fuente cargada", el que no completa es el future de carga del
          // motor; si aparecen los dos y tampoco arranca, el motor acepto el
          // comando y no llego a bufferear. Son investigaciones opuestas.
          final loadStarted = DateTime.now();
          await _loadStreamWithFreshRetry(
            track,
            streamUrl,
            headers,
            initialPos,
            isStale: isStale,
          );
          if (isStale()) return;
          _log('[Play] Fuente cargada por el motor en '
              '${DateTime.now().difference(loadStarted).inMilliseconds}ms.');

          // Si había una posición restaurada al iniciar la app, buscarla
          if (initialPos != null) {
            await _engine.seek(initialPos);
          }

          await _engine.play();
          _log('[Play] Comando play() entregado al motor.');
          _saveSession();
        } catch (e) {
          if (isStale()) return; // H-R5-2
          _failPlaybackLoad(track, e);
        }
        break;

      case ExtractionFailure(:final error, :final message):
        await _handleExtractionError(track, error, message);
        break;
    }
  }

  Future<void> _handleExtractionError(
    SyncoraTrack track,
    ExtractionError error,
    String? message,
  ) async {
    _log('[Play] Error $error: $message');

    if (error == ExtractionError.cancelled) {
      _log('[Play] Petición previa cancelada por superposición: omitiendo.');
      return;
    }

    if (error == ExtractionError.engineBroken) {
      await _handleEngineBroken(track, message);
      return;
    }

    if (error == ExtractionError.notFound || error == ExtractionError.unknownError) {
      _logicalFailureStreakTrackIds.add(track.id);
      // 7.C.2 (D-21): marcado de sesión, nunca persistido — nueva instancia
      // de Set, nunca mutación in-place (mismo patrón que las colas).
      final updatedUnavailable = Set<String>.from(_state.unavailableTrackIds)..add(track.id);
      _recordUnplayable(
        track,
        error == ExtractionError.notFound ? 'No se encontró en YouTube' : 'No se pudo obtener el audio',
      );

      if (_autoSkipsWithoutPlayback >= 1) {
        // 7.C.3 + ronda 10: guard de cascada — NO se llama a
        // _advanceAndPlay() de nuevo (eso seguiría saltando pistas rotas en
        // silencio). Antes cortaba al tercer fallo; ahora nunca hay dos
        // saltos automáticos seguidos. Se pausa el motor, igual que el guard
        // 403/red, y se deja un aviso para que la UI ofrezca seguir.
        _log('[Play] Guard de cascada: segundo fallo sin nada sonando entre medio — deteniendo auto-skip.');
        await _engine.pause();
        _state = _state.copyWith(
          lastError: error,
          lastErrorMessage: message,
          unavailableTrackIds: Set.unmodifiable(updatedUnavailable),
          notice: _nextNotice(
            kind: PlayerNoticeKind.cascadeGuard,
            message: 'Tampoco se pudo reproducir "${track.title}". Reproducción en pausa.',
          ),
        );
        _notify();
        _saveSession();
        return;
      }

      _autoSkipsWithoutPlayback++;
      _state = _state.copyWith(
        lastError: error,
        lastErrorMessage: message,
        unavailableTrackIds: Set.unmodifiable(updatedUnavailable),
        notice: _nextNotice(
          kind: PlayerNoticeKind.logicalSkip,
          message: '${track.title} no disponible — saltada',
          trackTitle: track.title,
        ),
      );
      _notify();
      // Cascada interna (posiblemente ya anidada dentro de un skipToNext()
      // guardado) — usa el núcleo sin guard, ver _advanceAndPlay().
      await _advanceAndPlay();
      return;
    }

    final canRetry = _retryPolicy.canRetry(track.id, error);
    if (canRetry) {
      _log('[Play] Reintentando (intento ${_retryPolicy.getAttemptCount(track.id)})...');
      await playCurrent();
      return;
    }

    _log('[Play] Pausa inmediata por $error persistente (guard 403).');
    final rawText = message?.toLowerCase() ?? '';
    _recordUnplayable(
      track,
      rawText.contains('not a bot') || rawText.contains('unusual traffic')
          ? 'YouTube pidió verificar la conexión'
          : error == ExtractionError.networkError
              ? 'Sin conexión con YouTube'
              : 'YouTube rechazó la reproducción',
    );
    await _engine.pause();
    // Ronda 8: el aviso llevaba el error técnico tal cual ("No se pudo extraer
    // la URL con clientes ([ANDROID, ...]). Detalle: ..."). El detalle sigue en
    // `lastErrorMessage` y en el log.
    final resolvedMessage = friendlyPauseMessage(error, message);
    _state = _state.copyWith(
      lastError: error,
      lastErrorMessage: message ?? resolvedMessage,
      // H-6: la pausa por 403/red persistente ya funcionaba desde la Fase 1,
      // pero el aviso visual que la acompaña nunca llegó a conectarse a
      // ningún widget — cablear el mismo mecanismo de `notice` que 7.C usa
      // para el toast de auto-skip lógico, con su propio tipo (nunca dice
      // "no disponible — saltada": acá no hubo skip, solo una pausa).
      notice: _nextNotice(
        kind: PlayerNoticeKind.persistentError,
        message: resolvedMessage,
      ),
    );
    _notify();
    _saveSession();
  }

  /// Texto del aviso cuando la reproducción se pausa por un error de red o de
  /// bloqueo de YouTube (ronda 8).
  @visibleForTesting
  static String friendlyPauseMessage(ExtractionError error, String? raw) {
    final text = raw?.toLowerCase() ?? '';
    if (text.contains('not a bot') || text.contains('unusual traffic')) {
      return 'YouTube pidió verificar esta conexión. Prueba con otra red (Wi-Fi o datos) '
          'y toca reproducir.';
    }
    if (error == ExtractionError.networkError) {
      return 'No se pudo conectar con YouTube. Revisa tu conexión y toca reproducir.';
    }
    return 'YouTube rechazó la reproducción. Espera un momento y toca reproducir.';
  }

  /// Fase 8.A: el motor de extracción está roto, no la canción. Se pausa sin
  /// saltar (saltar solo vaciaría la cola marcando todo como no disponible) y
  /// se les quita la marca a las pistas de la racha que llevó hasta aquí. El
  /// `EngineManager` ya está buscando un motor que funcione; si lo encuentra,
  /// [_onEngineEvent] reintenta esta misma pista.
  Future<void> _handleEngineBroken(SyncoraTrack track, String? message) async {
    _log('[Play] Motor de extracción roto: pausa sin auto-skip ($message).');
    await _engine.pause();
    final restored = Set<String>.from(_state.unavailableTrackIds)
      ..removeAll(_logicalFailureStreakTrackIds)
      ..remove(track.id);
    _resetLogicalFailureStreak();
    _awaitingEngineRecoveryTrackId = track.id;
    _state = _state.copyWith(
      // `idle` con pista actual: el siguiente play() rehace la extracción.
      engine: _state.engine.copyWith(
        processingState: AudioProcessingState.idle,
        playing: false,
      ),
      lastError: ExtractionError.engineBroken,
      lastErrorMessage: message,
      unavailableTrackIds: Set.unmodifiable(restored),
      notice: _nextNotice(
        kind: PlayerNoticeKind.engineBroken,
        message: 'YouTube cambió algo y el motor dejó de funcionar. Buscando un arreglo…',
      ),
    );
    _notify();
    _saveSession();
  }

  void _onEngineEvent(EngineEvent event) {
    if (_disposed) return;
    final waiting = _awaitingEngineRecoveryTrackId;
    if (waiting == null) return;
    switch (event) {
      case EngineEvent.recovered:
        _awaitingEngineRecoveryTrackId = null;
        _state = _state.copyWith(
          notice: _nextNotice(
            kind: PlayerNoticeKind.engineRecovered,
            message: 'Motor actualizado. Volviendo a reproducir…',
          ),
        );
        _notify();
        if (_state.currentTrack?.id == waiting && !_state.engine.playing) {
          playCurrent();
        }
      case EngineEvent.noFix:
        _state = _state.copyWith(
          notice: _nextNotice(
            kind: PlayerNoticeKind.engineNoFix,
            message: 'Todavía no hay un arreglo publicado. Tus descargas siguen sonando; '
                'la app lo volverá a buscar sola.',
          ),
        );
        _notify();
    }
  }

  void _onEngineState(AudioEngineState engineState) {
    final wasError = _state.engine.processingState == AudioProcessingState.error;
    final isNowError = engineState.processingState == AudioProcessingState.error;
    // Ronda 4 (H-R4-2): ¿el error llega con una pista cargada y en pausa?
    // Se mira ANTES de copiar el estado nuevo.
    final erroredWhilePaused = isNowError &&
        !wasError &&
        !_state.engine.playing &&
        _preparingPlaybackGeneration == null &&
        _state.currentTrack != null;

    _trackListenProgress(engineState);
    _noteRealPlayback(engineState);

    final previousEngine = _state.engine;
    _state = _state.copyWith(engine: _withRestoredPosition(engineState));
    _notifyEngineTick(previousEngine, _state.engine);

    _maybeSavePositionPeriodically();

    // Fase 7.D (rediseño): revisa en cada tick si corresponde disparar un
    // crossfade preventivo antes de que la pista actual llegue a su fin
    // natural — ver docstring de `_maybeCrossfadeProactively`.
    _maybeCrossfadeProactively(engineState);
    _maybePrefetchNext(engineState);

    // El motor nativo puede reportar un error de reproducción sin pasar por
    // ExtractionFailure (ej. MediaKitEngine detecta un EOF sin haber sonado
    // nada real — stream roto/403 — y lo traduce a `error`; JustAudioEngine
    // lo hace ante cualquier excepción de ExoPlayer). Antes nada escuchaba
    // esta transición: en Android el reproductor se quedaba trabado en
    // `error` sin avanzar; en Windows dependía por completo de que el propio
    // motor mintiera con `completed` para no trabarse. Solo reacciona en la
    // transición (no en cada re-emisión) para no disparar `skipToNext()` en
    // bucle.
    if (erroredWhilePaused) {
      // Ronda 4 (H-R4-2): con la reproducción en pausa, un error del motor
      // (la URL caducó o cambió la red mientras bufferizaba) disparaba el
      // salto automático, y el salto **reproduce**: la música arrancaba sola
      // estando en pausa. Ahora se deja la pista lista para reintentar: el
      // próximo play() rehace la extracción y retoma en el mismo segundo.
      final current = _state.currentTrack!;
      // La mayor de las dos: un tick del motor con la posición en 0 puede
      // llegar justo antes o justo después del error, y el error nunca hace
      // avanzar la canción.
      final previous = _state.engine.position;
      final position = engineState.position > previous ? engineState.position : previous;
      _log('[Play] Error del motor con la reproducción en pausa: sin auto-skip, '
          'se reintentará al pulsar play (${position.inSeconds}s).');
      _restoredPositionSeconds = position.inSeconds;
      _restoredPositionTrackId = current.id;
      _pausedAfterEngineError = true;
      _state = _state.copyWith(
        engine: _state.engine.copyWith(
          processingState: AudioProcessingState.idle,
          playing: false,
          position: position,
        ),
      );
      _notify();
      return;
    }

    // Ronda 10: un error durante la carga lo atiende el camino de carga
    // (reintento con URL nueva, `_failPlaybackLoad`). Desde just_audio 0.10
    // ese error también llega como estado del motor, y atenderlo aquí además
    // saltaba de pista en medio del reintento.
    if (isNowError && !wasError && _preparingPlaybackGeneration == null) {
      final previous = previousEngine.position;
      _handlePlaybackEngineError(engineState.position > previous ? engineState.position : previous);
    }
  }

  /// Error del motor con la pista sonando (ronda 10).
  ///
  /// - **A mitad de canción** (se cayó la conexión): se recarga la misma en
  ///   el mismo segundo, una vez. Antes se saltaba a la siguiente y se perdía.
  /// - **Al empezar**, o si la recarga también falla: se salta una vez; si ya
  ///   hubo un salto automático sin que sonara nada, se pausa (nunca dos
  ///   saltos seguidos, Pitfall #14). Play retoma ahí.
  void _handlePlaybackEngineError(Duration position) {
    final current = _state.currentTrack;
    if (current == null) return;

    if (position >= _midSongErrorThreshold && _engineRetryTrackId != current.id) {
      _engineRetryTrackId = current.id;
      _restoredPositionSeconds = position.inSeconds;
      _restoredPositionTrackId = current.id;
      _log('[Play] Se cortó la reproducción en ${position.inSeconds}s: se recarga la misma pista ahí.');
      // Núcleo sin guard, igual que la cascada de `_handleExtractionError`:
      // puede llegar con un skipToNext()/playFromQueue() en curso.
      unawaited(playCurrent());
      return;
    }

    final reason = position >= _midSongErrorThreshold ? 'Se cortó la reproducción' : 'El reproductor no pudo reproducir el audio';
    _recordUnplayable(current, reason);

    if (_autoSkipsWithoutPlayback >= 1 || _engineRetryTrackId == current.id) {
      _log('[Play] El motor de audio falló otra vez: pausa en vez de saltar.');
      if (position > Duration.zero) {
        _restoredPositionSeconds = position.inSeconds;
        _restoredPositionTrackId = current.id;
      }
      // El motor se queda en `error` (sin fuente): play() la recarga
      // (`_nothingLoaded`) y el SO la sigue viendo en pausa.
      _pausedAfterEngineError = true;
      _state = _state.copyWith(
        lastError: ExtractionError.unknownError,
        lastErrorMessage: 'El motor de audio no pudo reproducir esta pista.',
        notice: _nextNotice(
          kind: PlayerNoticeKind.persistentError,
          message: 'No se pudo reproducir "${current.title}". Toca reproducir para reintentar.',
        ),
      );
      _notify();
      _saveSession();
      return;
    }

    _log('[Play] El motor de audio reportó un error de reproducción — saltando a la siguiente pista.');
    _autoSkipsWithoutPlayback++;
    _state = _state.copyWith(
      lastError: ExtractionError.unknownError,
      lastErrorMessage: 'El motor de audio no pudo reproducir esta pista.',
      notice: _nextNotice(
        kind: PlayerNoticeKind.logicalSkip,
        message: '${current.title} no se pudo reproducir — saltada',
        trackTitle: current.title,
      ),
    );
    _notify();
    // Puede dispararse mientras un skipToNext()/playFromQueue() guardado
    // ya está en curso — usa el núcleo sin guard, igual que en
    // _handleExtractionError.
    unawaited(_advanceAndPlay());
  }

  /// Ronda 8 (H-R8-13): `media_kit` emite el estado unas 15 veces por
  /// segundo mientras suena (casi todas solo con la posición nueva), y cada
  /// emisión notificaba a la UI: la barra de progreso y los tiempos se
  /// repintaban a 15 fps, 4-10 % de una GPU integrada con la app quieta. A la
  /// UI le basta la posición unas 4 veces por segundo (una barra de una
  /// canción de 3 minutos avanza menos de un píxel cada medio segundo).
  ///
  /// Solo se espacian los ticks que cambian la posición y nada más; play,
  /// pausa, carga, duración o un salto (seek) se publican al instante. La
  /// lógica interna (escuchas, crossfade, precarga) sigue viendo cada tick.
  static const Duration _positionNotifyInterval = Duration(milliseconds: 250);
  DateTime? _lastPositionNotifyAt;

  void _notifyEngineTick(AudioEngineState previous, AudioEngineState next) {
    final positionOnly = previous.playing == next.playing &&
        previous.processingState == next.processingState &&
        previous.duration == next.duration &&
        previous.speed == next.speed &&
        previous.volume == next.volume;
    final jump = (next.position - previous.position).abs() > const Duration(seconds: 1);
    final now = DateTime.now();
    final last = _lastPositionNotifyAt;
    if (positionOnly && !jump && last != null && now.difference(last) < _positionNotifyInterval) return;
    _lastPositionNotifyAt = now;
    _notify();
  }

  /// Mantiene la posición restaurada visible en la barra hasta que la
  /// reproducción arranque de verdad.
  ///
  /// `_restoreSession` deja la posición guardada en el estado, pero el motor
  /// sigue emitiendo su propio estado en reposo (posición 0, sin reproducir)
  /// y el tick siguiente la pisaba: por eso la barra "aparecía en el segundo
  /// 0" aunque al pulsar Play el audio sí arrancara donde el usuario lo
  /// dejó (eso lo resuelve `_restoredPositionSeconds` en `playCurrent`).
  ///
  /// La ventana no puede filtrarse a la pista siguiente: está atada al id de
  /// la pista dueña ([_restoredPositionTrackId]) y solo aplica mientras el
  /// motor reporte posición 0 y no esté reproduciendo. En cuanto suena algo,
  /// deja de aplicarse sola — no hay bandera que limpiar (§2.3 de
  /// `correcciones_qa_post_fase_7.md`).
  AudioEngineState _withRestoredPosition(AudioEngineState engineState) {
    final pending = _restoredPositionSeconds;
    if (pending == null || pending <= 0) return engineState;
    if (_restoredPositionTrackId == null) return engineState;
    if (_state.currentTrack?.id != _restoredPositionTrackId) return engineState;
    if (engineState.playing || engineState.position != Duration.zero) {
      return engineState;
    }
    return engineState.copyWith(position: Duration(seconds: pending));
  }

  /// Persiste la sesión cada [_periodicSessionSaveInterval] mientras suena
  /// algo, para que cerrar la app en medio de una canción no guarde la
  /// posición del último evento discreto (normalmente el segundo 0).
  ///
  /// No escribe en el motor de audio ni programa temporizadores propios: se
  /// engancha al tick que el motor ya emite. La escritura en disco es
  /// atómica y single-flight (ver `PlayerSessionStorage`), así que subir la
  /// frecuencia no puede corromper el archivo.
  void _maybeSavePositionPeriodically() {
    if (!_state.engine.playing) return;
    final now = DateTime.now();
    final last = _lastPeriodicSessionSave;
    if (last != null && now.difference(last) < _periodicSessionSaveInterval) {
      return;
    }
    _lastPeriodicSessionSave = now;
    _saveSession();
  }

  /// Saca al motor del estado `loading` cuando la carga fallo.
  ///
  /// El spinner de la UI (mini reproductor, pantalla completa, cabeceras de
  /// playlist/album) se dibuja con `loading`/`buffering`. `setUrl` emite
  /// `loading` al empezar, asi que cualquier fallo posterior que no vuelva a
  /// emitir deja la UI girando indefinidamente aunque el controlador si haya
  /// registrado el error. Volver a `idle` ademas habilita el reintento
  /// explicito del usuario: `play()` con estado `idle` y una pista actual
  /// rehace `playCurrent()` completo.
  void _failPlaybackLoad(SyncoraTrack track, Object error) {
    _log('[Play] Error cargando en motor: $error');
    _recordUnplayable(track, 'El reproductor no pudo abrir el audio');
    // Ronda 10: con otra canción en cola se salta una vez, como cuando no hay
    // coincidencia; nunca dos saltos seguidos (ver
    // [_autoSkipsWithoutPlayback]). Sin siguiente, o tras otro salto, se
    // queda en pausa como siempre.
    final hasNext = _state.manualQueue.isNotEmpty || _state.autoQueue.isNotEmpty;
    if (hasNext && _autoSkipsWithoutPlayback == 0) {
      _autoSkipsWithoutPlayback++;
      _state = _state.copyWith(
        engine: _state.engine.copyWith(processingState: AudioProcessingState.idle, playing: false),
        lastError: ExtractionError.unknownError,
        lastErrorMessage: 'No se pudo iniciar la reproduccion: $error',
        notice: _nextNotice(
          kind: PlayerNoticeKind.logicalSkip,
          message: '${track.title} no se pudo reproducir — saltada',
          trackTitle: track.title,
        ),
      );
      _notify();
      unawaited(_advanceAndPlay());
      return;
    }
    _state = _state.copyWith(
      engine: _state.engine.copyWith(
        processingState: AudioProcessingState.idle,
        playing: false,
      ),
      lastError: ExtractionError.unknownError,
      lastErrorMessage: 'No se pudo iniciar la reproduccion: $error',
      notice: _nextNotice(
        kind: PlayerNoticeKind.persistentError,
        message: 'No se pudo iniciar "${track.title}". Toca reproducir para reintentar.',
      ),
    );
    _notify();
  }

  Future<void> _onComplete() async {
    // Ronda 8 (H-R8-1): con una pista cargándose, el motor viene de un
    // `stop()` y no hay ninguna canción que pueda haber terminado. `just_audio`
    // repetía el aviso de fin de la anterior justo en ese `stop()` y, desde
    // que el guard de "siguiente" ya no cubre la carga (H-R5-2), ese segundo
    // aviso avanzaba otra vez: se saltaba una canción de cada dos.
    if (_preparingPlaybackGeneration != null) {
      _log('[Play] Fin de pista ignorado: se está cargando la siguiente.');
      return;
    }
    // Guard contra "estaba en pausa y de repente se puso a sonar sola"
    // (reportado en Windows). `media_kit` puede emitir una completion espuria
    // con el motor parado; atenderla dispara `skipToNext()`, que reproduce.
    //
    // La condición es precisa a propósito: `_lastPauseWasUserInitiated` solo
    // está en `true` cuando la última acción de transporte fue una pausa
    // PEDIDA POR EL USUARIO sin un play posterior (ver [pause]/[play]). El
    // fin natural de una pista nunca pasa por ahí, así que esto no puede
    // frenar un avance legítimo.
    if (_lastPauseWasUserInitiated && !_state.engine.playing) {
      _log('[Play] Fin de pista ignorado: el usuario tiene la reproducción en pausa.');
      return;
    }
    // Ronda 4 (H-R4-2): misma completion espuria, pero con la pausa causada
    // por el sistema (foco de audio) y no por el usuario. Un fin natural llega
    // con la posición al final de la pista; uno con el motor parado a mitad
    // de canción no es un fin real y atenderlo reproduciría la siguiente.
    final engineDuration = _state.engine.duration;
    if (!_state.engine.playing &&
        engineDuration > Duration.zero &&
        _state.engine.position < engineDuration - const Duration(seconds: 5)) {
      _log('[Play] Fin de pista ignorado: el motor estaba parado a mitad de la pista.');
      return;
    }

    // Completar naturalmente implica haber sonado el 100% de la pista, así
    // que en la inmensa mayoría de los casos el umbral D-16 ya se cruzó
    // durante `_trackListenProgress` (llamado en cada tick de posición). Esta
    // llamada extra es una red de seguridad para pistas muy cortas o motores
    // que no emiten un último tick de posición justo antes de completar —
    // por eso lee `_engine.position` en vivo en vez de reutilizar
    // `_state.engine` (que ya fue procesado por el último tick y no
    // capturaría nada nuevo).
    _trackListenProgress(_state.engine.copyWith(position: _engine.position));

    // Con un crossfade en curso, el avance de cola YA se hizo al arrancar el
    // fade: la única completion que puede llegar acá es la del motor
    // saliente terminando su propia pista (normalmente el wrapper ya no
    // escucha sus streams, pero hay una ventana entre `_commitAdvanceTo` y
    // el swap interno del motor en la que sí). Atenderla dispararía un
    // segundo avance para la misma transición — parte de la cascada de
    // "saltó 6 canciones" del reporte de pruebas manuales.
    if (_isCrossfading) {
      _log('[Crossfade] Fin de pista ignorado: llegó del motor saliente con un crossfade en curso.');
      return;
    }

    if (_state.repeatMode == SyncoraRepeatMode.one) {
      // Repetir es una vuelta nueva, no la continuación de la anterior — sin
      // esto, una pista en repeat-one solo se registraba en su primera
      // vuelta (Fase 7.0 — hallazgo de revisión).
      final current = _state.currentTrack;
      if (current != null) _beginListenTracking(current);
      await _engine.seek(Duration.zero);
      await _engine.play();
      return;
    }
    await _skipToNext(natural: true);
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  void _log(String msg) {
    // `dev.log` es lo que efectivamente aparece en la consola/DevTools que
    // se está usando para depurar — `_logController` no tiene ningún
    // suscriptor en la app hoy, así que sin esto los mensajes de este
    // controlador (y los del motor de audio, reenviados vía `logStream`)
    // eran invisibles en la práctica, a diferencia de los `[JS] ...` del
    // isolate de extracción, que sí llaman a `dev.log` directamente.
    dev.log(msg, name: 'SyncoraPlayer');
    if (!_logController.isClosed) _logController.add(msg);

    // `MediaKitEngine` puede apagar Skip Silence por su cuenta si libmpv
    // rechaza el filtro `af` (ver docstring de `_applySilenceFilter`) — sin
    // este chequeo, `_state.skipSilence` se queda en `true` para siempre y
    // el toggle de Configuración sigue mostrando "activado" aunque el motor
    // ya lo haya desactivado internamente. No requiere cambiar el contrato
    // de `AudioEngine`: se apoya en el `logStream` que ya existía.
    if (msg.contains('[SkipSilenceAutoDisabled]') && _state.skipSilence) {
      _state = _state.copyWith(skipSilence: false);
      _notify();
    }
  }

  @override
  void dispose() {
    // Última oportunidad de registrar la escucha en curso si ya cruzó el
    // umbral antes de que se cierre la app/controlador. Lee la posición en
    // vivo (ver `_onComplete`) para que esto sea una red de seguridad real.
    _trackListenProgress(_state.engine.copyWith(position: _engine.position));
    // Cierra la escucha en curso con el tiempo real antes de irse: si no, se
    // quedaría guardada con los ~30s del umbral.
    _finalizeListenEntry();
    _listenFlushTimer?.cancel();
    _listenFlushTimer = null;
    _disposed = true;
    _engineSub?.cancel();
    _completionSub?.cancel();
    _engineLogSub?.cancel();
    _engineEventSub?.cancel();
    _logController.close();
    _engine.dispose();
    super.dispose();
  }
}
