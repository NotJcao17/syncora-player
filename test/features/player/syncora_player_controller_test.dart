import 'dart:async';
import 'dart:convert';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:syncora_player/core/extraction/engine/engine_manager.dart' show EngineEvent;
import 'package:syncora_player/core/extraction/extraction_service.dart';
import 'package:syncora_player/core/extraction/models/extraction_request.dart';
import 'package:syncora_player/core/extraction/models/extraction_result.dart';
import 'package:syncora_player/data/apis/deezer_api.dart';
import 'package:syncora_player/data/local_db/syncora_database.dart';
import 'package:syncora_player/features/player/audio_engine/audio_engine_state.dart';
import 'package:syncora_player/features/player/audio_engine/media_kit_engine.dart';
import 'package:syncora_player/features/player/player_models.dart';
import 'package:syncora_player/features/player/radio/radio_service.dart';
import 'package:syncora_player/features/player/session/player_session_storage.dart';
import 'package:syncora_player/features/player/syncora_player_controller.dart';

class FakeAudioEngine implements AudioEngine {
  final _stateController = StreamController<AudioEngineState>.broadcast();
  final _completionController = StreamController<void>.broadcast();
  final _logStreamController = StreamController<String>.broadcast();

  AudioEngineState _state = AudioEngineState.initial;

  @override
  Stream<AudioEngineState> get stateStream => _stateController.stream;

  @override
  Stream<void> get completionStream => _completionController.stream;

  @override
  Stream<String> get logStream => _logStreamController.stream;

  void emitError() {
    emitState(_state.copyWith(processingState: AudioProcessingState.error));
  }

  AudioEngineState get currentState => _state;

  @override
  Duration get position => _state.position;

  @override
  Duration get duration => _state.duration;

  void emitState(AudioEngineState newState) {
    _state = newState;
    _stateController.add(_state);
  }

  /// Mueve la posición "en vivo" del motor SIN emitir un tick por el stream
  /// — simula que el motor ya avanzó pero el controlador aún no procesó esa
  /// posición vía `_onEngineState` (el caso que ejercita la red de
  /// seguridad de `_onComplete`/`dispose`, que lee `_engine.position`
  /// directamente en vez de esperar al próximo tick).
  void setLivePositionOnly(Duration position) {
    _state = _state.copyWith(position: position);
  }

  void triggerCompletion() {
    _completionController.add(null);
  }

  /// Ronda 8 (H-R8-1): imita a `just_audio`, cuyo `stop()` publica
  /// `playing: false` con el estado todavía en `completed` y eso volvía a
  /// disparar el aviso de fin de pista.
  bool reemitCompletionOnStop = false;

  /// Fin natural de la pista tal como lo publican los motores reales.
  void completeNaturally() {
    emitState(_state.copyWith(
      playing: false,
      processingState: AudioProcessingState.completed,
      position: _state.duration,
    ));
    triggerCompletion();
  }

  String? lastUrl;
  Duration? lastInitialPosition;
  int setUrlCallCount = 0;

  /// Semantica REAL de un motor que no logra cargar la fuente: emite
  /// `loading` y su future nunca completa (pitfall #27 -- un fake que
  /// resuelve al instante no puede ver este fallo).
  bool stallSetUrl = false;

  /// El motor lanza al intentar cargar (fuente invalida, headers rechazados).
  bool throwOnSetUrl = false;

  /// Cuantas de las primeras llamadas a `setUrl` fallan cuando
  /// [throwOnSetUrl] esta activo. `null` = fallan todas (comportamiento
  /// original). Ronda 3 (A3): permite simular el caso real que motivo el
  /// reintento -- un fallo transitorio que el segundo intento resuelve.
  int? failSetUrlTimes;

  /// Ronda 18: con qué falla [setUrl] (por defecto, un error genérico).
  Object? setUrlError;

  @override
  Future<void> setUrl(String url, {Map<String, String>? headers, Duration? initialPosition}) async {
    lastUrl = url;
    lastInitialPosition = initialPosition;
    setUrlCallCount++;
    _loadedSource = url;
    final shouldThrow =
        throwOnSetUrl && (failSetUrlTimes == null || setUrlCallCount <= failSetUrlTimes!);
    if (stallSetUrl || shouldThrow) {
      emitState(_state.copyWith(processingState: AudioProcessingState.loading));
      if (shouldThrow) throw setUrlError ?? StateError('el motor no pudo abrir la fuente');
      await Completer<void>().future; // nunca completa
      return;
    }
    emitState(_state.copyWith(
      processingState: AudioProcessingState.ready,
      duration: const Duration(seconds: 180),
    ));
  }

  // Fase 7.D: tracking de llamadas para verificar delegación exacta desde
  // `CrossfadeAudioEngine` (ver crossfade_audio_engine_test.dart) — mismo
  // patrón que `lastUrl`/`setUrlCallCount` de arriba, para `setLocalSource`.
  String? lastLocalSourcePath;
  int setLocalSourceCallCount = 0;

  @override
  Future<void> setLocalSource(String path, {Duration? initialPosition}) async {
    lastLocalSourcePath = path;
    setLocalSourceCallCount++;
    _loadedSource = path;
    emitState(_state.copyWith(
      processingState: AudioProcessingState.ready,
      duration: const Duration(seconds: 180),
    ));
  }

  int playCallCount = 0;

  /// Fuente que tenía cargada el motor en cada `play()` (`null` = ninguna,
  /// tras un `stop()`). Ronda 14: un play que llega mientras se prepara otra
  /// pista reanudaba la vieja una fracción de segundo.
  final playedSources = <String?>[];
  String? _loadedSource;

  @override
  Future<void> play() async {
    playCallCount++;
    playedSources.add(_loadedSource);
    emitState(_state.copyWith(playing: true));
  }

  // Revisión de código: `expect(engine.playing, isFalse)` por sí solo pasa
  // trivialmente si nada llegó a reproducirse nunca (el estado inicial ya
  // es `playing: false`) — no distingue "se pausó de verdad" de "nunca sonó
  // nada". Contar llamadas reales a pause() permite verificar que el guard
  // 403/H-6 y el guard de cascada (7.C.3) de verdad invocan al motor.
  int pauseCallCount = 0;

  @override
  Future<void> pause() async {
    pauseCallCount++;
    emitState(_state.copyWith(playing: false));
  }

  int stopCallCount = 0;

  @override
  Future<void> stop() async {
    stopCallCount++;
    _loadedSource = null;
    if (reemitCompletionOnStop && _state.processingState == AudioProcessingState.completed) {
      triggerCompletion();
    }
    emitState(_state.copyWith(
      playing: false,
      processingState: AudioProcessingState.idle,
    ));
  }

  int microFadeOutCallCount = 0;

  @override
  Future<void> microFadeOut() async {
    microFadeOutCallCount++;
  }

  @override
  Future<void> seek(Duration position) async {
    emitState(_state.copyWith(position: position));
  }

  int setSpeedCallCount = 0;

  @override
  Future<void> setSpeed(double speed) async {
    setSpeedCallCount++;
    emitState(_state.copyWith(speed: speed));
  }

  @override
  Future<void> setVolume(double volume) async {
    emitState(_state.copyWith(volume: volume));
  }

  // Fase 7.D: tracking para verificar que `CrossfadeAudioEngine` propaga
  // Skip Silence al motor entrante (bug corregido en revisión de código:
  // `_standby` nunca lo recibía mientras dormía).
  bool? lastSkipSilence;
  int setSkipSilenceCallCount = 0;

  @override
  Future<void> setSkipSilenceEnabled(bool enabled) async {
    lastSkipSilence = enabled;
    setSkipSilenceCallCount++;
  }

  // Fase 7.D: stub sin fade real — solo registra la llamada (path/duration)
  // para que los tests de crossfade en el controlador puedan verificar que
  // se invocó en vez de la secuencia normal de stop+load+play. El fade de
  // verdad se prueba contra `CrossfadeAudioEngine` (que sí envuelve motores
  // reales/fake) en su propio archivo de test.
  String? lastCrossfadePath;
  Duration? lastCrossfadeDuration;
  int crossfadeCallCount = 0;

  @override
  Future<void> crossfadeToLocalSource(String path, Duration duration) async {
    crossfadeCallCount++;
    lastCrossfadePath = path;
    lastCrossfadeDuration = duration;
    emitState(_state.copyWith(
      processingState: AudioProcessingState.ready,
      duration: const Duration(seconds: 180),
      playing: true,
    ));
  }

  @override
  void dispose() {
    _stateController.close();
    _completionController.close();
    _logStreamController.close();
  }
}

class TestableExtractionService implements ExtractionService {
  final StreamController<String> _logController = StreamController<String>.broadcast();
  int extractCount = 0;
  ExtractionError? forcedError;
  // Permite marcar ids específicos como "no encontrados" (a diferencia de
  // `forcedError`, que aplica a TODOS los ids) — usado para probar cascadas
  // de auto-skip de varios pasos sin que la pista "buena" también falle.
  final Set<String> notFoundIds = {};
  // Fase 8.A: ids para los que el motor de extracción "está roto".
  final Set<String> engineBrokenIds = {};

  // Permite retener la resolución de un videoId concreto hasta que el test
  // la complete a mano — reproduce a voluntad la carrera de "extracción
  // vieja y lenta resuelve después de que el usuario ya cambió de pista".
  final Map<String, Completer<ExtractionResult>> _held = {};

  Completer<ExtractionResult> holdResolution(String videoId) {
    final completer = Completer<ExtractionResult>();
    _held[videoId] = completer;
    return completer;
  }

  @override
  Stream<String> get onLogMessage => _logController.stream;

  @override
  Future<ExtractionResult> extractUrl(
    String videoId, {
    String? trackTitle,
    String? trackArtist,
    int? durationSeconds,
    ExtractionPriority priority = ExtractionPriority.streaming,
    String? quality,
  }) async {
    extractCount++;
    final held = _held.remove(videoId);
    if (held != null) {
      return held.future;
    }
    if (forcedError != null) {
      return ExtractionFailure(
        requestId: 'req_$extractCount',
        error: forcedError!,
        message: 'Forced error $forcedError',
      );
    }

    if (engineBrokenIds.contains(videoId)) {
      return ExtractionFailure(
        requestId: 'req_$extractCount',
        error: ExtractionError.engineBroken,
        message: 'Streaming data not available',
        suspectEngine: true,
      );
    }

    if (videoId == 'not_found_track' || notFoundIds.contains(videoId)) {
      return ExtractionFailure(
        requestId: 'req_$extractCount',
        error: ExtractionError.notFound,
        message: 'Track not found',
      );
    }

    return ExtractionSuccess(
      requestId: 'req_$extractCount',
      streamUrl: 'https://example.com/audio_$videoId.mp3',
      headers: const {},
    );
  }

  int resetCount = 0;

  @override
  void resetEngine() => resetCount++;

  @override
  void dispose() {
    _logController.close();
  }
}

/// Doble de [PlayerSessionStorage] (Fase 7.F.2): reproduce, sin tocar el
/// filesystem, el único estado real por el que `currentTrack` puede ser
/// null con `manualQueue` no vacía -- una sesión restaurada tras un
/// `setQueue([])` guardado (ver el comentario de `_restoreSession` en
/// `syncora_player_controller.dart`). `PlayerSessionStorage` no es una
/// interfaz, pero sus métodos son subclasseables.
class _FakeRestoredSessionStorage extends PlayerSessionStorage {
  final List<SyncoraTrack> manualQueue;
  _FakeRestoredSessionStorage({required this.manualQueue});

  @override
  Future<PlayerSessionData?> loadSession() async {
    return PlayerSessionData(
      currentTrack: null,
      currentOrigin: null,
      manualQueue: manualQueue,
      autoQueue: const [],
      originalContextTracks: const [],
      history: const [],
      positionSeconds: 0,
      repeatMode: SyncoraRepeatMode.off,
      shuffle: false,
    );
  }

  @override
  Future<void> saveSession({
    required SyncoraTrack? currentTrack,
    required QueueOrigin? currentOrigin,
    required List<SyncoraTrack> manualQueue,
    required List<SyncoraTrack> autoQueue,
    required List<SyncoraTrack> originalContextTracks,
    required List<HistoryEntry> history,
    required int positionSeconds,
    double volume = 1.0,
    required SyncoraRepeatMode repeatMode,
    required bool shuffle,
    String? activeContextId,
  }) async {}
}

/// Doble de [PlayerSessionStorage] que hace un round trip REAL por JSON en
/// memoria (mismo `toJson`/`fromJson` que el archivo de disco), para poder
/// verificar de punta a punta qué sobrevive a un reinicio de la app sin
/// tocar el filesystem.
class RoundTripSessionStorage extends PlayerSessionStorage {
  Map<String, dynamic>? raw;
  int saveCount = 0;

  @override
  Future<void> saveSession({
    required SyncoraTrack? currentTrack,
    required QueueOrigin? currentOrigin,
    required List<SyncoraTrack> manualQueue,
    required List<SyncoraTrack> autoQueue,
    required List<SyncoraTrack> originalContextTracks,
    required List<HistoryEntry> history,
    required int positionSeconds,
    double volume = 1.0,
    required SyncoraRepeatMode repeatMode,
    required bool shuffle,
    String? activeContextId,
  }) async {
    saveCount++;
    final session = PlayerSessionData(
      currentTrack: currentTrack,
      currentOrigin: currentOrigin,
      manualQueue: manualQueue,
      autoQueue: autoQueue,
      originalContextTracks: originalContextTracks,
      history: history,
      positionSeconds: positionSeconds,
      volume: volume,
      repeatMode: repeatMode,
      shuffle: shuffle,
      activeContextId: activeContextId,
    );
    raw = jsonDecode(jsonEncode(session.toJson())) as Map<String, dynamic>;
  }

  @override
  Future<PlayerSessionData?> loadSession() async =>
      raw == null ? null : PlayerSessionData.fromJson(raw!);
}

/// Fake de [RadioService] (Fase 7.B): sobreescribe [generateBatch] para no
/// hacer ninguna llamada de red real. `RadioService` es una clase concreta
/// (no una interfaz), así que extenderla y sobreescribir el único método
/// con I/O es el equivalente directo a `FakeAudioEngine`/
/// `TestableExtractionService` de este mismo archivo.
class FakeRadioService extends RadioService {
  FakeRadioService({this.nextBatch = const []});

  /// Lote que devolverá `generateBatch` la próxima vez que se llame (salvo
  /// que haya una resolución retenida vía [holdNextBatch]).
  List<SyncoraTrack> nextBatch;
  int callCount = 0;
  List<SyncoraTrack>? lastContextTracks;
  Set<String>? lastExcludeIds;

  /// Todos los sets de exclusion recibidos, en orden. Hace falta porque un
  /// mismo disparo puede hacer DOS llamadas (el intento filtrado por la
  /// memoria de sugerencias y, si sale vacio, el reintento permitiendo
  /// repetir), y `lastExcludeIds` solo conserva el segundo.
  final List<Set<String>> excludeIdsHistory = [];
  Completer<List<SyncoraTrack>>? _held;

  /// Retiene la resolución de la próxima llamada a `generateBatch` hasta que
  /// el test complete el `Completer` devuelto — reproduce a voluntad la
  /// carrera de "el lote llega tarde, después de que el usuario ya cambió
  /// de contexto" (mismo patrón que `TestableExtractionService.holdResolution`
  /// en este archivo).
  Completer<List<SyncoraTrack>> holdNextBatch() {
    final completer = Completer<List<SyncoraTrack>>();
    _held = completer;
    return completer;
  }

  @override
  Future<List<SyncoraTrack>> generateBatch({
    required List<SyncoraTrack> contextTracks,
    required Set<String> excludeIds,
  }) async {
    callCount++;
    lastContextTracks = contextTracks;
    lastExcludeIds = excludeIds;
    excludeIdsHistory.add(excludeIds);
    final held = _held;
    if (held != null) {
      _held = null;
      return held.future;
    }
    // El servicio real NUNCA devuelve algo que esté en `excludeIds` (Pitfall
    // #27: un doble debe imitar la semántica, no solo la firma). Sin esto no
    // se podía comprobar que la memoria de sugerencias de la ronda 3 bis
    // hiciera efecto.
    return nextBatch.where((t) => !excludeIds.contains(t.id)).toList();
  }
}

void main() {
  group('SyncoraPlayerController Tests', () {
    late FakeAudioEngine engine;
    late TestableExtractionService extractionService;
    late SyncoraPlayerController controller;

    final testTracks = [
      const SyncoraTrack(id: 'track1', title: 'Track 1'),
      const SyncoraTrack(id: 'track2', title: 'Track 2'),
      const SyncoraTrack(id: 'track3', title: 'Track 3'),
    ];

    setUp(() {
      engine = FakeAudioEngine();
      extractionService = TestableExtractionService();
      controller = SyncoraPlayerController(
        engine: engine,
        extractionService: extractionService,
      );
      controller.init();
    });

    tearDown(() {
      controller.dispose();
    });

    test('1. Estado inicial es idle (no playing)', () {
      expect(controller.state.engine.playing, isFalse);
      expect(controller.state.manualQueue, isEmpty);
      expect(controller.state.autoQueue, isEmpty);
      expect(controller.state.currentTrack, isNull);
      expect(controller.state.currentOrigin, isNull);
    });

    test('2. play() -> estado transiciona a playing', () async {
      await controller.setQueue(testTracks, autoplay: false);
      expect(controller.state.engine.playing, isFalse);

      await controller.play();
      expect(controller.state.engine.playing, isTrue);
    });

    test('3. pause() -> estado transiciona a paused', () async {
      await controller.setQueue(testTracks, autoplay: true);
      expect(controller.state.engine.playing, isTrue);

      await controller.pause();
      expect(controller.state.engine.playing, isFalse);
    });

    test('4. Error rateLimited persistente -> exactamente 1 reintento -> pausado (guard 403)', () async {
      extractionService.forcedError = ExtractionError.rateLimited;

      await controller.setQueue([testTracks[0]], autoplay: true);

      // Intento 1 + 1 reintento = 2 llamadas a extractUrl
      expect(extractionService.extractCount, 2);
      expect(controller.state.lastError, ExtractionError.rateLimited);
      expect(controller.state.engine.playing, isFalse);
    });

    test('4b. Ronda 8: el aviso de pausa por bloqueo es legible, sin el error técnico', () {
      final bot = SyncoraPlayerController.friendlyPauseMessage(
        ExtractionError.rateLimited,
        "No se pudo extraer la URL con clientes ([VISIONOS, ANDROID, WEB]). Detalle: Error: "
        "Streaming data not available (LOGIN_REQUIRED: Sign in to confirm you're not a bot)",
      );
      expect(bot, contains('otra red'));
      expect(bot, isNot(contains('ANDROID')));
      expect(
        SyncoraPlayerController.friendlyPauseMessage(ExtractionError.networkError, 'SocketException'),
        contains('Revisa tu conexión'),
      );
    });

    test('5. Error notFound -> auto-skip inmediato (sin reintento)', () async {
      final queueWithBadTrack = [
        const SyncoraTrack(id: 'not_found_track', title: 'Bad Track'),
        const SyncoraTrack(id: 'track2', title: 'Track 2'),
      ];

      await controller.setQueue(queueWithBadTrack, autoplay: true);

      // notFound no debe reintentar la pista 1, debe hacer auto-skip a pista 2
      expect(controller.state.currentTrack?.id, 'track2');
      expect(controller.state.currentOrigin, QueueOrigin.auto);
    });

    test('6. skipToNext() en cola de 3 -> avanza consumiendo la automática en orden', () async {
      await controller.setQueue(testTracks, autoplay: true);
      expect(controller.state.currentTrack?.id, 'track1');

      await controller.skipToNext();
      expect(controller.state.currentTrack?.id, 'track2');

      await controller.skipToNext();
      expect(controller.state.currentTrack?.id, 'track3');
    });

    test('7. Repeat one -> al completarse, vuelve a la misma pista', () async {
      await controller.setQueue(testTracks, autoplay: true);
      controller.setRepeatMode(SyncoraRepeatMode.one);

      expect(controller.state.currentTrack?.id, 'track1');

      // Simular evento de finalización del engine
      engine.triggerCompletion();
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'track1');
      expect(controller.state.engine.playing, isTrue);
    });

    test('7b. H-R8-1: un fin de pista repetido al cargar la siguiente no salta otra canción', () async {
      engine.reemitCompletionOnStop = true;
      final four = [...testTracks, const SyncoraTrack(id: 'track4', title: 'Track 4')];
      await controller.setQueue(four, autoplay: true);
      expect(controller.state.currentTrack?.id, 'track1');

      engine.completeNaturally();
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 'track2');
      expect(controller.state.autoQueue.map((t) => t.id), ['track3', 'track4']);

      engine.completeNaturally();
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 'track3');
    });

    test('7e. H-R8-3: la siguiente se precarga al final y se reproduce sin otra extracción', () async {
      await controller.setQueue(testTracks, autoplay: true);
      final before = extractionService.extractCount;

      // A mitad de canción no se precarga nada.
      engine.emitState(engine.currentState.copyWith(position: const Duration(seconds: 60)));
      await pumpEventQueue();
      expect(extractionService.extractCount, before);

      // En los últimos 30 s, una sola precarga aunque lleguen varios ticks.
      engine.emitState(engine.currentState.copyWith(position: const Duration(seconds: 160)));
      engine.emitState(engine.currentState.copyWith(position: const Duration(seconds: 161)));
      await pumpEventQueue();
      expect(extractionService.extractCount, before + 1);

      engine.completeNaturally();
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 'track2');
      expect(controller.state.engine.playing, isTrue);
      expect(extractionService.extractCount, before + 1);
    });

    test('7f. H-R8-3: una precarga fallida no cambia nada, se extrae de nuevo', () async {
      await controller.setQueue(testTracks, autoplay: true);
      extractionService.forcedError = ExtractionError.networkError;
      engine.emitState(engine.currentState.copyWith(position: const Duration(seconds: 170)));
      await pumpEventQueue();
      extractionService.forcedError = null;
      final before = extractionService.extractCount;

      engine.completeNaturally();
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 'track2');
      expect(controller.state.engine.playing, isTrue);
      expect(extractionService.extractCount, before + 1);
    });

    test('7g. H-R8-13: los ticks de solo posición se publican a la UI como mucho 4 veces por segundo', () async {
      await controller.setQueue(testTracks, autoplay: true);
      await pumpEventQueue();
      var notifications = 0;
      controller.addListener(() => notifications++);

      for (var i = 1; i <= 15; i++) {
        engine.emitState(engine.currentState.copyWith(position: Duration(milliseconds: 1000 + i * 66)));
      }
      await pumpEventQueue();
      expect(notifications, lessThanOrEqualTo(1));
      // El estado sí está al día aunque no se haya notificado.
      expect(controller.state.engine.position, const Duration(milliseconds: 1990));

      // Pausa y salto (seek) se publican siempre al instante.
      notifications = 0;
      engine.emitState(engine.currentState.copyWith(position: const Duration(seconds: 90)));
      engine.emitState(engine.currentState.copyWith(playing: false));
      await pumpEventQueue();
      expect(notifications, 2);
    });

    test('7c. H-R8-2: pausar y luego elegir otra canción no deja su final trabado', () async {
      await controller.setQueue(testTracks, autoplay: true);
      await controller.pause();

      // Sin pulsar play: el usuario elige otra canción (o pulsa "siguiente").
      await controller.skipToNext();
      expect(controller.state.currentTrack?.id, 'track2');
      expect(controller.state.engine.playing, isTrue);

      engine.completeNaturally();
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 'track3');
    });

    test('7d. H-R8-2: lo mismo al poner una lista nueva tras pausar', () async {
      await controller.setQueue(testTracks, autoplay: true);
      await controller.pause();
      await controller.setQueue(testTracks, startIndex: 1, autoplay: true);

      engine.completeNaturally();
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 'track3');
    });

    test(
        '8. Extracción vieja y lenta no pisa el motor tras un cambio de pista '
        'posterior (guard de generación, ver bug reportado en Fase C)', () async {
      await controller.setQueue(testTracks, autoplay: false);

      // track1 empieza a resolverse pero se queda "colgada" a propósito —
      // simula una extracción de Fase C que tarda mucho (varios candidatos,
      // varios clientes) porque la pista no tiene un match bueno y fácil.
      final held = extractionService.holdResolution('track1');
      final firstPlay = controller.playCurrent();
      await pumpEventQueue();

      // Mientras la extracción de track1 sigue pendiente, el usuario cambia
      // a track2 (primera de la automática) — esta sí resuelve de inmediato.
      await controller.playFromQueue(QueueOrigin.auto, 0);
      expect(controller.state.currentTrack?.id, 'track2');
      expect(engine.lastUrl, contains('track2'));
      final urlCountAfterTrack2 = engine.setUrlCallCount;

      // Ahora, tarde, la extracción huérfana de track1 por fin resuelve con
      // éxito. Sin el guard de generación, esto pisaría el motor con la URL
      // de track1 aunque el usuario ya esté en track2.
      held.complete(ExtractionSuccess(
        requestId: 'stale_req',
        streamUrl: 'https://example.com/audio_track1.mp3',
        headers: const {},
      ));
      await firstPlay;
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'track2', reason: 'no debe volver a track1');
      expect(engine.lastUrl, contains('track2'), reason: 'el motor no debe recibir la URL vieja de track1');
      expect(engine.setUrlCallCount, urlCountAfterTrack2, reason: 'la resolución obsoleta no debe llamar a setUrl de nuevo');
    });

    test(
        '9. AudioProcessingState.error del motor dispara auto-skip en vez de trabarse '
        '(antes solo se manejaba ExtractionFailure, no un fallo del motor nativo)', () async {
      await controller.setQueue(testTracks, autoplay: true);
      expect(controller.state.currentTrack?.id, 'track1');

      engine.emitError();
      await pumpEventQueue();

      // skipToNext() limpia lastError al avanzar (clearError: true) — mismo
      // comportamiento ya existente para ExtractionError.notFound, el error
      // es transitorio por diseño. Lo que importa aquí es que sí avanzó en
      // vez de quedarse trabado en processingState.error para siempre.
      expect(controller.state.currentTrack?.id, 'track2', reason: 'debe saltar a la siguiente pista, no quedarse trabado');
    });

    test(
        '10. Un fallo notFound dentro de un "siguiente" salta a una pista reproducible '
        '(P1.8: el guard real de _isTransitioning no debe bloquear la cascada interna)', () async {
      // Ronda 10: antes encadenaba dos fallos seguidos; ahora el segundo
      // pausa (ver el grupo 7.C). Lo que se fija aquí sigue igual: el salto
      // automático anidado dentro de un skipToNext() guardado no se bloquea.
      final chain = [
        const SyncoraTrack(id: 'ok', title: 'Ok'),
        const SyncoraTrack(id: 'bad1', title: 'Bad 1'),
        const SyncoraTrack(id: 'good', title: 'Good'),
      ];
      extractionService.notFoundIds.add('bad1');

      await controller.setQueue(chain, autoplay: true);
      await controller.skipToNext();

      // Si el guard hubiera bloqueado la cascada interna (bug que introduciría
      // una implementación ingenua de "if (_isTransitioning) return;" aplicada
      // también a las llamadas anidadas de _handleExtractionError), esto se
      // habría quedado trabado en bad1.
      expect(controller.state.currentTrack?.id, 'good',
          reason: 'debe saltar la pista rota sin trabarse en ella');
      expect(controller.state.engine.playing, isTrue);
    });

    test('11. Dos "siguiente" seguidos avanzan dos pistas sin esperar la carga (ronda 5, H-R5-2)',
        () async {
      await controller.setQueue(testTracks, autoplay: true); // current=track1, autoQueue=[track2,track3]

      // La extracción de track2 queda retenida: el segundo toque llega con la
      // primera carga todavía en curso, como en el teléfono.
      final held = extractionService.holdResolution('track2');
      final first = controller.skipToNext();
      final second = controller.skipToNext();
      await second;
      held.complete(const ExtractionSuccess(requestId: 'late', streamUrl: 'https://example.com/late.mp3', headers: {}));
      await first;
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'track3',
          reason: 'cada toque cuenta: el guard ya no se sostiene durante la carga');
      expect(engine.lastUrl, 'https://example.com/audio_track3.mp3',
          reason: 'la carga vieja de track2 se descarta al resolver tarde');
      expect(controller.state.notice, isNull, reason: 'una carga descartada no es un error que mostrar');
      expect(controller.state.isPreparing, isFalse);
    });
  });

  // Ronda 5: "Mejorar cola" rápida, sin IA.
  group('SyncoraPlayerController — Mejorar cola con recomendaciones (ronda 5)', () {
    test('intercala una recomendación cada 3 pistas, marcadas y sin tocar la cola manual', () async {
      final radio = FakeRadioService(nextBatch: [
        for (var i = 0; i < 3; i++) SyncoraTrack(id: 'rec$i', title: 'Rec $i', artist: 'R'),
      ]);
      final controller = SyncoraPlayerController(
        engine: FakeAudioEngine(),
        extractionService: TestableExtractionService(),
        radioService: radio,
        radioEnabledGetter: () => false, // sin cola infinita de por medio
      );
      controller.init();
      addTearDown(controller.dispose);

      final tracks = [for (var i = 0; i < 10; i++) SyncoraTrack(id: 't$i', title: 'T$i', artistId: 1)];
      await controller.setQueue(tracks, autoplay: false);
      controller.addToQueue(const SyncoraTrack(id: 'manual', title: 'Manual'));

      final added = await controller.improveQueueWithRecommendations();

      expect(added, 3);
      final auto = controller.state.autoQueue;
      expect(auto.map((t) => t.id).take(8).toList(), ['t1', 't2', 't3', 'rec0', 't4', 't5', 't6', 'rec1']);
      expect(auto.where((t) => t.isSuggested).length, 3);
      expect(controller.state.manualQueue.map((t) => t.id), ['manual']);
      expect(radio.lastExcludeIds, containsAll(['t0', 't5', 'manual']),
          reason: 'no recomienda lo que ya está en la cola, el contexto o suena ahora');
    });

    test('regenerar con una recomendación sonando rehace la cola desde la playlist, no desde la radio',
        () async {
      final radio = FakeRadioService(nextBatch: [
        for (var i = 0; i < 3; i++) SyncoraTrack(id: 'rec$i', title: 'Rec $i', artist: 'R'),
      ]);
      final controller = SyncoraPlayerController(
        engine: FakeAudioEngine(),
        extractionService: TestableExtractionService(),
        radioService: radio,
        radioEnabledGetter: () => true,
      );
      controller.init();
      addTearDown(controller.dispose);

      final tracks = [for (var i = 0; i < 10; i++) SyncoraTrack(id: 't$i', title: 'T$i', artistId: 1)];
      await controller.setQueue(tracks, autoplay: false);
      await controller.improveQueueWithRecommendations();
      // Avanzar hasta la primera recomendación (t1, t2, t3, rec0).
      for (var i = 0; i < 4; i++) {
        await controller.skipToNext();
      }
      expect(controller.state.currentTrack?.id, 'rec0');

      expect(controller.regenerateAutoQueue(), isTrue);
      final ids = controller.state.autoQueue.map((t) => t.id).toList();
      expect(ids, containsAll(['t4', 't5', 't9']), reason: 'debe volver a la playlist, no a solo radio');
      expect(ids.any((id) => id.startsWith('rec')), isFalse);
    });

    test('sin radio disponible no hace nada', () async {
      final controller = SyncoraPlayerController(
        engine: FakeAudioEngine(),
        extractionService: TestableExtractionService(),
      );
      controller.init();
      addTearDown(controller.dispose);
      await controller.setQueue(const [SyncoraTrack(id: 'a', title: 'A')], autoplay: false);
      expect(await controller.improveQueueWithRecommendations(), 0);
    });
  });

  // Fase 7.0.2 / 7.0.5: registro de historial de escucha (umbral D-16).
  group('SyncoraPlayerController — registro de historial de escucha (7.0.2)', () {
    late FakeAudioEngine engine;
    late TestableExtractionService extractionService;
    late SyncoraPlayerController controller;
    late SyncoraDatabase db;

    setUp(() {
      engine = FakeAudioEngine();
      extractionService = TestableExtractionService();
      db = SyncoraDatabase(NativeDatabase.memory());
      controller = SyncoraPlayerController(
        engine: engine,
        extractionService: extractionService,
        listeningHistoryDao: db.listeningHistoryDao,
      );
      controller.init();
    });

    tearDown(() async {
      controller.dispose();
      await db.close();
    });

    /// Simula que el motor reporta un avance natural de posición de 1s por
    /// tick (como haría el positionStream real de just_audio/media_kit)
    /// mientras reproduce. `pumpEventQueue()` deja que el StreamController
    /// del engine notifique al controlador entre cada tick.
    Future<void> playSeconds(int fromInclusive, int toInclusive) async {
      for (var s = fromInclusive; s <= toInclusive; s++) {
        engine.emitState(controller.state.engine.copyWith(
          playing: true,
          position: Duration(seconds: s),
        ));
        await pumpEventQueue();
      }
    }

    // Ronda 3, C1 (H-R3-5). El registro se insertaba cada vez que se cruzaba
    // el umbral, sin mirar si esa pista ya tenia una escucha reciente.
    test('volver a la misma pista NO crea una segunda escucha', () async {
      final track = SyncoraTrack(id: 't1', title: 'Larga', duration: const Duration(seconds: 200));
      await controller.setQueue([track], autoplay: true);
      await playSeconds(1, 35);

      var history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1);

      // El usuario da "anterior" y vuelve a esta pista: `_beginListenTracking`
      // reinicia el acumulado, asi que se vuelve a cruzar el umbral.
      await controller.setQueue([track], autoplay: true);
      await playSeconds(1, 35);

      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1, reason: 'es la misma escucha continuada, no una reproduccion nueva');
    });

    test('la escucha continuada SUMA los minutos, no los pisa', () async {
      // Escenario del reporte: media cancion, cerrar la app, volver y
      // terminarla. Debe quedar una escucha con los minutos de las dos partes.
      final track = SyncoraTrack(id: 't1', title: 'Larga', duration: const Duration(seconds: 400));
      await controller.setQueue([track], autoplay: true);
      await playSeconds(1, 40);

      var history = await db.listeningHistoryDao.getRecentHistory();
      final primeraParte = history.single.durationListenedMs;
      expect(primeraParte, greaterThanOrEqualTo(30000));

      await controller.setQueue([track], autoplay: true);
      await playSeconds(1, 40);

      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1);
      expect(
        history.single.durationListenedMs,
        greaterThan(primeraParte),
        reason: 'reutilizar la fila no puede perder los minutos ya contados',
      );
    });

    test('una escucha YA COMPLETA no se fusiona: es una reproduccion nueva', () async {
      // Frontera de C1 con la decision de diseño de la Fase 7.0 (repeat-one
      // cuenta cada vuelta). Poner la misma cancion otra vez despues de
      // haberla escuchado entera son dos escuchas reales.
      final track = SyncoraTrack(id: 't1', title: 'Corta', duration: const Duration(seconds: 40));
      await controller.setQueue([track], autoplay: true);
      await playSeconds(1, 40);

      var history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1);

      await controller.setQueue([track], autoplay: true);
      await playSeconds(1, 40);

      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 2, reason: 'sono entera dos veces: dos escuchas');
    });

    test('pistas distintas siguen registrandose por separado', () async {
      final a = SyncoraTrack(id: 't1', title: 'A', duration: const Duration(seconds: 200));
      final b = SyncoraTrack(id: 't2', title: 'B', duration: const Duration(seconds: 200));

      await controller.setQueue([a], autoplay: true);
      await playSeconds(1, 35);
      await controller.setQueue([b], autoplay: true);
      await playSeconds(1, 35);

      final history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 2);
    });

    test('justo por debajo del umbral absoluto (29s de 200s) -> no registra', () async {
      final track = SyncoraTrack(id: 't1', title: 'Larga', duration: const Duration(seconds: 200));
      await controller.setQueue([track], autoplay: true);

      await playSeconds(1, 29);

      final history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty);
    });

    test('justo en/por encima del umbral absoluto (30s de 200s) -> registra', () async {
      final track = SyncoraTrack(id: 't1', title: 'Larga', duration: const Duration(seconds: 200));
      await controller.setQueue([track], autoplay: true);

      await playSeconds(1, 30);

      final history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1);
      expect(history.first.trackId, track.deezerId);
    });

    test('pista corta (<60s): manda la regla del 50% en vez de los 30s', () async {
      // 40s de duración -> mitad = 20s, menor que el mínimo absoluto de 30s.
      final track = SyncoraTrack(id: 't1', title: 'Corta', duration: const Duration(seconds: 40));
      await controller.setQueue([track], autoplay: true);

      await playSeconds(1, 19);
      var history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty, reason: '19s < 20s (50% de 40s): no debe registrar todavía');

      await playSeconds(20, 20);
      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1, reason: '20s alcanza el 50% de 40s: debe registrar');
    });

    test('un seek manual hacia adelante no infla el tiempo acumulado', () async {
      final track = SyncoraTrack(id: 't1', title: 'Larga', duration: const Duration(seconds: 200));
      await controller.setQueue([track], autoplay: true);

      // 10s reproducidos de forma natural.
      await playSeconds(1, 10);

      // Seek manual grande hacia adelante: 10s -> 190s. Si esto se contara
      // como tiempo escuchado (180s) superaría el umbral de sobra.
      engine.emitState(controller.state.engine.copyWith(
        playing: true,
        position: const Duration(seconds: 190),
      ));
      await pumpEventQueue();

      var history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty, reason: 'el salto del seek no debe contarse como tiempo escuchado');

      // 19s más de reproducción natural desde la nueva posición (10 + 19 = 29s reales).
      await playSeconds(191, 209);
      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty, reason: 'acumulado real = 29s, todavía bajo el umbral de 30s');

      // 1s más: acumulado real = 30s -> cruza el umbral.
      await playSeconds(210, 210);
      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1);
    });

    test('no cuenta dos veces si el usuario retrocede (seek hacia atrás) dentro de la misma pista',
        () async {
      final track = SyncoraTrack(id: 't1', title: 'Larga', duration: const Duration(seconds: 200));
      await controller.setQueue([track], autoplay: true);

      await playSeconds(1, 30); // cruza el umbral y registra
      var history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1);

      // El usuario retrocede y vuelve a escuchar un tramo ya sonado.
      engine.emitState(controller.state.engine.copyWith(
        playing: true,
        position: const Duration(seconds: 5),
      ));
      await pumpEventQueue();
      await playSeconds(6, 25);

      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1, reason: 'la misma instancia de reproducción no debe registrarse dos veces');
    });

    test('cambiar de pista antes de cruzar el umbral no registra esa instancia', () async {
      final track1 = SyncoraTrack(id: 't1', title: 'Uno', duration: const Duration(seconds: 200));
      final track2 = SyncoraTrack(id: 't2', title: 'Dos', duration: const Duration(seconds: 200));
      await controller.setQueue([track1, track2], autoplay: true);

      await playSeconds(1, 10); // solo 10s, bajo el umbral de 30s

      await controller.skipToNext();
      await pumpEventQueue();

      final history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty, reason: 'la pista 1 nunca cruzó el umbral antes del skip');
      expect(controller.state.currentTrack?.id, 't2');
    });

    test('completar la pista naturalmente dispara el registro', () async {
      // 10s de duración -> umbral = 5s (mitad, menor que 30s).
      final track = SyncoraTrack(id: 't1', title: 'Corta', duration: const Duration(seconds: 10));
      await controller.setQueue([track], autoplay: true);

      await playSeconds(1, 10);
      engine.triggerCompletion();
      await pumpEventQueue();

      final history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1);
    });

    test('pausar y reanudar no pierde el progreso acumulado ni cuenta tiempo en pausa', () async {
      final track = SyncoraTrack(id: 't1', title: 'Larga', duration: const Duration(seconds: 200));
      await controller.setQueue([track], autoplay: true);

      await playSeconds(1, 15); // 15s acumulados

      // Pausa: no debe sumar tiempo aunque "pase tiempo" mientras está pausado.
      engine.emitState(controller.state.engine.copyWith(playing: false));
      await pumpEventQueue();

      // Reanuda desde la misma posición (15s) y sigue sumando desde ahí.
      await playSeconds(16, 29);
      var history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty, reason: '15 + 14 = 29s, todavía bajo el umbral de 30s');

      await playSeconds(30, 30);
      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1, reason: 'se conservó el progreso previo a la pausa: 30s en total');
    });

    // Regresión (revisión de código de Fase 7.0): cada una de estas cubre un
    // camino que reinicia/repite la pista actual SIN pasar por
    // `_beginListenTracking`, o que trataba una vuelta nueva como
    // continuación de la anterior.
    test('repeat-one: cada vuelta completa se registra por separado, no solo la primera', () async {
      // 10s de duración -> umbral = 5s (mitad, menor que 30s).
      final track = SyncoraTrack(id: 't1', title: 'Corta', duration: const Duration(seconds: 10));
      await controller.setQueue([track], autoplay: true);
      controller.setRepeatMode(SyncoraRepeatMode.one);

      await playSeconds(1, 10);
      engine.triggerCompletion(); // primera vuelta: cruza el umbral y hace seek(0)+play()
      await pumpEventQueue();

      var history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1, reason: 'la primera vuelta debe registrarse');

      await playSeconds(1, 10); // segunda vuelta completa, desde 0 otra vez
      engine.triggerCompletion();
      await pumpEventQueue();

      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 2,
          reason: 'una segunda vuelta completa en repeat-one debe registrarse también, no perderse');
    });

    test('reiniciar la pista actual con "anterior" (>3s) exige un nuevo umbral completo, no funde ambos intentos',
        () async {
      final track = SyncoraTrack(id: 't1', title: 'Larga', duration: const Duration(seconds: 200));
      await controller.setQueue([track], autoplay: true);

      await playSeconds(1, 20); // 20s, bajo el umbral de 30s

      await controller.skipToPrevious(); // posición > 3s, un solo tap -> reinicia la pista actual
      await pumpEventQueue();
      engine.emitState(controller.state.engine.copyWith(playing: true, position: Duration.zero));
      await pumpEventQueue();

      var history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty, reason: 'el reinicio no debe heredar los 20s previos como si fueran continuos');

      await playSeconds(1, 29);
      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty, reason: 'tras el reinicio hacen falta 30s nuevos completos, no 10s (30-20)');

      await playSeconds(30, 30);
      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1, reason: 'se registra una sola vez, con el acumulado post-reinicio');
    });

    test('cola de 1 pista en repeat-all: dos pasadas parciales no se funden en una sola escucha', () async {
      final track = SyncoraTrack(id: 't1', title: 'Larga', duration: const Duration(seconds: 200));
      await controller.setQueue([track], autoplay: true);
      controller.setRepeatMode(SyncoraRepeatMode.all);

      await playSeconds(1, 16); // primera pasada: 16s, bajo el umbral de 30s
      await controller.skipToNext(); // cola de 1 pista + repeat-all -> vuelve a la misma pista
      await pumpEventQueue();

      var history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty, reason: 'ninguna pasada individual llegó a 16s+16s=32s de forma continua');

      // El fake no resetea `position` solo por cargar una fuente nueva (a
      // diferencia de un motor real); se simula aquí el tick de posición=0
      // con el que arrancaría la segunda pasada.
      engine.emitState(controller.state.engine.copyWith(playing: true, position: Duration.zero));
      await pumpEventQueue();

      await playSeconds(1, 16); // segunda pasada: otros 16s desde cero
      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty,
          reason: 'con el fix, cada pasada reinicia el acumulado: 16s de la segunda pasada, no 32s fundidos');

      await playSeconds(17, 30);
      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1, reason: 'la segunda pasada por sí sola sí alcanza los 30s y se registra');
    });

    test('red de seguridad de _onComplete: captura la posición en vivo aunque el último tick esté desactualizado',
        () async {
      // 10s de duración -> umbral = 5s.
      final track = SyncoraTrack(id: 't1', title: 'Corta', duration: const Duration(seconds: 10));
      await controller.setQueue([track], autoplay: true);

      // Ticks reales hasta 3s (bajo el umbral de 5s).
      await playSeconds(1, 3);
      var history = await db.listeningHistoryDao.getRecentHistory();
      expect(history, isEmpty);

      // El motor ya llegó a 5s (cruzando el umbral) pero no se emitió un
      // tick de posición para eso antes de la finalización -- exactamente
      // el caso que la red de seguridad debe cubrir. El salto (3s -> 5s) se
      // mantiene dentro de `_maxNaturalPositionJump` a propósito: esto NO es
      // un seek, es la brecha normal entre el último tick y la finalización.
      engine.setLivePositionOnly(const Duration(seconds: 5));
      engine.triggerCompletion();
      await pumpEventQueue();

      history = await db.listeningHistoryDao.getRecentHistory();
      expect(history.length, 1,
          reason: 'la red de seguridad debe leer la posición en vivo del motor, no la del último tick procesado');
    });
  });

  // Fase 7.A: modelo de cola dual (manual + automática). Ver
  // docs/plan_fase_7.md decisiones D-1/D-2/D-3.
  group('SyncoraPlayerController — cola dual (Fase 7.A)', () {
    late FakeAudioEngine engine;
    late TestableExtractionService extractionService;
    late SyncoraPlayerController controller;

    final testTracks = [
      const SyncoraTrack(id: 'track1', title: 'Track 1'),
      const SyncoraTrack(id: 'track2', title: 'Track 2'),
      const SyncoraTrack(id: 'track3', title: 'Track 3'),
    ];

    setUp(() {
      engine = FakeAudioEngine();
      extractionService = TestableExtractionService();
      controller = SyncoraPlayerController(
        engine: engine,
        extractionService: extractionService,
      );
      controller.init();
    });

    tearDown(() {
      controller.dispose();
    });

    test('reorderQueue reordena solo dentro de la sección indicada, sin afectar la otra', () async {
      await controller.setQueue(testTracks, autoplay: false); // current=track1, autoQueue=[track2,track3]
      controller.addToQueue(const SyncoraTrack(id: 'm1', title: 'Manual 1'));
      controller.addToQueue(const SyncoraTrack(id: 'm2', title: 'Manual 2'));
      controller.addToQueue(const SyncoraTrack(id: 'm3', title: 'Manual 3'));

      controller.reorderQueue(QueueOrigin.manual, 0, 2); // mover m1 después de m2
      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['m2', 'm1', 'm3']);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['track2', 'track3'],
          reason: 'reordenar la manual no debe afectar la automática');

      controller.reorderQueue(QueueOrigin.auto, 1, 0); // mover track3 al frente de la automática
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['track3', 'track2']);
      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['m2', 'm1', 'm3'],
          reason: 'reordenar la automática no debe afectar la manual');
    });

    test('agregar 2 pistas manuales seguidas mantiene orden FIFO (A luego B, D-2)', () async {
      // Con algo ya "actual" (setQueue), addToQueue no promueve nada — aísla
      // el comportamiento FIFO puro del P0.3 (promoción cuando no hay nada
      // sonando), cubierto en un test aparte más abajo.
      await controller.setQueue(testTracks, autoplay: false);
      controller.addToQueue(const SyncoraTrack(id: 'a', title: 'A'));
      controller.addToQueue(const SyncoraTrack(id: 'b', title: 'B'));
      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['a', 'b']);
    });

    test('playNext inserta al frente de la manual, no al final', () async {
      await controller.setQueue(testTracks, autoplay: false);
      controller.addToQueue(const SyncoraTrack(id: 'a', title: 'A'));
      controller.playNext(const SyncoraTrack(id: 'urgent', title: 'Urgente'));
      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['urgent', 'a']);
    });

    // P0.3: sin esto, agregar una pista a la cola manual cuando no hay nada
    // sonando la dejaba inalcanzable (nadie más que un skipToNext/anterior
    // la recuperaba, y no había nada de qué avanzar).
    test('addToQueue promueve la pista a currentTrack si no había nada sonando (P0.3)', () {
      expect(controller.state.currentTrack, isNull);
      controller.addToQueue(const SyncoraTrack(id: 'a', title: 'A'));
      expect(controller.state.currentTrack?.id, 'a');
      expect(controller.state.currentOrigin, QueueOrigin.manual);
      expect(controller.state.manualQueue, isEmpty, reason: 'la pista promovida sale de la cola manual');
      expect(controller.state.engine.playing, isFalse,
          reason: 'la promoción NO debe forzar autoplay — deja "listo, pausado"');
    });

    test('playNext promueve la pista a currentTrack si no había nada sonando (P0.3)', () {
      expect(controller.state.currentTrack, isNull);
      controller.playNext(const SyncoraTrack(id: 'urgent', title: 'Urgente'));
      expect(controller.state.currentTrack?.id, 'urgent');
      expect(controller.state.currentOrigin, QueueOrigin.manual);
      expect(controller.state.manualQueue, isEmpty);
      expect(controller.state.engine.playing, isFalse);
    });

    test('cambiar shuffle no toca manualQueue, solo reordena autoQueue', () async {
      await controller.setQueue(testTracks, autoplay: false);
      controller.addToQueue(const SyncoraTrack(id: 'manual1', title: 'Manual'));

      controller.setShuffle(true);

      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['manual1']);
      expect(controller.state.shuffle, isTrue);
      expect(controller.state.autoQueue.map((t) => t.id).toSet(), {'track2', 'track3'},
          reason: 'shuffle solo reordena la automática, no debe perder ni ganar pistas');
    });

    test('setQueue (cambiar de playlist) no toca manualQueue, sí reemplaza autoQueue/originalContextTracks', () async {
      await controller.setQueue(testTracks, autoplay: false);
      controller.addToQueue(const SyncoraTrack(id: 'manual1', title: 'Manual'));

      final newTracks = [
        const SyncoraTrack(id: 'n1', title: 'N1'),
        const SyncoraTrack(id: 'n2', title: 'N2'),
      ];
      await controller.setQueue(newTracks, autoplay: false, activeContextId: 'playlist_new');

      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['manual1'],
          reason: 'D-1: la manual sobrevive a cambios de contexto/playlist');
      expect(controller.state.currentTrack?.id, 'n1');
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['n2']);
      expect(controller.state.originalContextTracks.map((t) => t.id).toList(), ['n1', 'n2']);
    });

    test('"anterior" tras consumir una pista manual vuelve a esa pista manual, no a la automática', () async {
      await controller.setQueue(testTracks, autoplay: true); // current=track1, autoQueue=[track2,track3]
      controller.playNext(const SyncoraTrack(id: 'manual1', title: 'Manual'));

      await controller.skipToNext(); // D-1: manual precede -> current=manual1
      expect(controller.state.currentTrack?.id, 'manual1');
      expect(controller.state.currentOrigin, QueueOrigin.manual);

      await controller.skipToPrevious();
      expect(controller.state.currentTrack?.id, 'track1');
      expect(controller.state.currentOrigin, QueueOrigin.auto);
      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['manual1'],
          reason: 'manual1 debe volver al frente de su propia cola de origen');
    });

    test('deslizar a "anterior" con más de 3 s sonando va a la pista anterior, no la reinicia', () async {
      await controller.setQueue(testTracks, autoplay: true);
      await controller.skipToNext();
      expect(controller.state.currentTrack?.id, 'track2');
      engine.emitState(controller.state.engine.copyWith(playing: true, position: const Duration(seconds: 20)));
      await pumpEventQueue();

      await controller.skipToPrevious(restartIfPlayed: false);
      expect(controller.state.currentTrack?.id, 'track1');
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['track2', 'track3']);
    });

    test('avanzar consume la pista de su cola de origen (se elimina)', () async {
      await controller.setQueue(testTracks, autoplay: true);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['track2', 'track3']);

      await controller.skipToNext();
      expect(controller.state.currentTrack?.id, 'track2');
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['track3'],
          reason: 'track2 debe salir de autoQueue al consumirse');
    });

    test('la manual precede a la automática incluso si esta ya estaba "en curso" cuando se agregó la manual',
        () async {
      await controller.setQueue(testTracks, autoplay: true); // current=track1, autoQueue=[track2,track3]
      await controller.skipToNext(); // current=track2, autoQueue=[track3] — automática ya en curso

      controller.addToQueue(const SyncoraTrack(id: 'manual1', title: 'Manual'));

      await controller.skipToNext();
      expect(controller.state.currentTrack?.id, 'manual1', reason: 'D-1: manual siempre antes que automática');
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['track3'],
          reason: 'priorizar la manual no debe tocar la automática');
    });

    test('repeat-all regenera autoQueue desde originalContextTracks cuando ambas colas se agotan', () async {
      final twoTracks = [
        const SyncoraTrack(id: 'r1', title: 'R1'),
        const SyncoraTrack(id: 'r2', title: 'R2'),
      ];
      await controller.setQueue(twoTracks, autoplay: true);
      controller.setRepeatMode(SyncoraRepeatMode.all);

      await controller.skipToNext();
      expect(controller.state.currentTrack?.id, 'r2');
      expect(controller.state.autoQueue, isEmpty);

      await controller.skipToNext(); // ambas colas vacías -> regenerar desde originalContextTracks
      expect(controller.state.currentTrack?.id, 'r1');
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['r2']);
    });

    test('removeFromQueue no afecta currentTrack ni historial (la pista nunca sonó)', () async {
      await controller.setQueue(testTracks, autoplay: true);
      controller.addToQueue(const SyncoraTrack(id: 'm1', title: 'M1'));
      controller.addToQueue(const SyncoraTrack(id: 'm2', title: 'M2'));

      controller.removeFromQueue(QueueOrigin.manual, 0); // quita m1
      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['m2']);
      expect(controller.state.currentTrack?.id, 'track1');
      expect(controller.state.history, isEmpty);
    });

    test('clearQueue vacía solo la cola manual, sin tocar autoQueue, currentTrack ni historial', () async {
      await controller.setQueue(testTracks, autoplay: true); // current=track1, autoQueue=[track2,track3]
      controller.addToQueue(const SyncoraTrack(id: 'm1', title: 'M1'));

      controller.clearQueue();

      expect(controller.state.manualQueue, isEmpty);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['track2', 'track3']);
      expect(controller.state.currentTrack?.id, 'track1');
    });

    // D-1: la cola automática (lo que sigue del contexto/playlist activo)
    // nunca debe vaciarse por "Limpiar cola" -- solo lo agregado a mano.
    test('clearQueue no toca originalContextTracks: repeat-all sigue pudiendo regenerar la auto', () async {
      await controller.setQueue(testTracks, autoplay: true); // current=track1, autoQueue=[track2,track3]
      controller.setRepeatMode(SyncoraRepeatMode.all);

      controller.clearQueue();
      expect(controller.state.originalContextTracks, isNotEmpty);

      await controller.skipToNext();
      expect(controller.state.currentTrack?.id, 'track2',
          reason: 'la cola automática sigue intacta tras clearQueue, ajena a la manual');
    });

    test('playFromQueue descarta las pistas anteriores al índice (nunca sonaron, no van a historial)', () async {
      await controller.setQueue(testTracks, autoplay: true); // current=track1, autoQueue=[track2,track3]

      await controller.playFromQueue(QueueOrigin.auto, 1); // saltar directo a track3
      expect(controller.state.currentTrack?.id, 'track3');
      expect(controller.state.autoQueue, isEmpty, reason: 'track2 (anterior al índice) se descarta, no queda en cola');
      expect(controller.state.history.map((h) => h.track.id).toList(), ['track1'],
          reason: 'la pista que sí sonaba (track1) sí va al historial');
    });
  });

  group('SyncoraPlayerController — "Crear cola con IA" (Fase 7.F.2)', () {
    late FakeAudioEngine engine;
    late TestableExtractionService extractionService;
    late SyncoraPlayerController controller;

    final testTracks = [
      const SyncoraTrack(id: 'track1', title: 'Track 1'),
      const SyncoraTrack(id: 'track2', title: 'Track 2'),
      const SyncoraTrack(id: 'track3', title: 'Track 3'),
    ];

    setUp(() {
      engine = FakeAudioEngine();
      extractionService = TestableExtractionService();
      controller = SyncoraPlayerController(
        engine: engine,
        extractionService: extractionService,
      );
      controller.init();
    });

    tearDown(() {
      controller.dispose();
    });

    test('addAllToQueue agrega todas al final de la manual, en una sola mutación, respetando FIFO (D-2)',
        () async {
      await controller.setQueue(testTracks, autoplay: false); // current=track1
      controller.addToQueue(const SyncoraTrack(id: 'existing', title: 'Existing'));

      controller.addAllToQueue([
        const SyncoraTrack(id: 'ai1', title: 'AI 1'),
        const SyncoraTrack(id: 'ai2', title: 'AI 2'),
      ]);

      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['existing', 'ai1', 'ai2']);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['track2', 'track3'],
          reason: 'D-1: nunca toca la automática');
    });

    test('addAllToQueue con lista vacía es un no-op', () async {
      await controller.setQueue(testTracks, autoplay: false);
      controller.addAllToQueue(const []);
      expect(controller.state.manualQueue, isEmpty);
    });

    test('addAllToQueue promueve la primera a currentTrack si no había nada sonando', () {
      controller.addAllToQueue([
        const SyncoraTrack(id: 'a', title: 'A'),
        const SyncoraTrack(id: 'b', title: 'B'),
      ]);
      expect(controller.state.currentTrack?.id, 'a');
      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['b']);
    });

    test('interleaveIntoAutoQueue mete una sugerencia cada 2 pistas de la cola (ronda 4), sin tocar la manual',
        () async {
      final sixTracks = List.generate(6, (i) => SyncoraTrack(id: 'a$i', title: 'A$i'));
      await controller.setQueue(sixTracks, autoplay: false); // current=a0, autoQueue=[a1..a5] (5 pistas)
      // Con 5 pistas y 2 sugerencias, el paso fijo 2 da el mismo resultado
      // que daba el adaptativo; la diferencia se ve con colas largas (test
      // de abajo).
      controller.addToQueue(const SyncoraTrack(id: 'manual1', title: 'Manual'));

      controller.interleaveIntoAutoQueue([
        const SyncoraTrack(id: 'ai1', title: 'AI 1'),
        const SyncoraTrack(id: 'ai2', title: 'AI 2'),
      ]);

      // autoQueue previa: [a1,a2,a3,a4,a5] (5 pistas), 2 sugerencias -> paso
      // adaptativo = 5~/2 = 2 (no el fijo "cada 3" del plan original: con
      // paso fijo la 2da sugerencia quedaba pegada en bloque al final en
      // vez de repartida -- hallazgo de la revisión de 7.F.2). Se inserta
      // una sugerida cada 2 pistas automáticas, ambas quedan intercaladas.
      expect(controller.state.autoQueue.map((t) => t.id).toList(),
          ['a1', 'a2', 'ai1', 'a3', 'a4', 'ai2', 'a5']);
      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['manual1'],
          reason: 'D-1: intercalar nunca toca la cola manual');
    });

    test(
        'interleaveIntoAutoQueue tras restaurar una sesión con currentTrack null y manualQueue no '
        'vacía NO promueve una pista manual a "sonando ahora" (D-1, hallazgo de revisión de 7.F.2)',
        () async {
      // Reproduce el estado documentado en `_restoreSession`
      // (`syncora_player_controller.dart`): una sesión restaurada puede
      // tener `manualQueue` no vacía con `currentTrack` null (ej. tras un
      // `setQueue([])` guardado). Antes del fix, el `_advance()` de
      // conveniencia de `interleaveIntoAutoQueue` (pensado para arrancar
      // algo si no había nada sonando) ignoraba ese caso y promovía la
      // primera pista de la cola MANUAL del usuario a "sonando ahora" como
      // efecto secundario de una operación de IA sobre la automática --
      // justo lo que D-1 prohíbe. `PlayerSessionStorage` no es mockeable
      // por interfaz (es una clase concreta que escribe a disco), pero sí
      // es subclasseable -- `_FakeRestoredSessionStorage` sobreescribe
      // `loadSession()` para reproducir exactamente ese estado sin tocar el
      // filesystem.
      final restoredController = SyncoraPlayerController(
        engine: FakeAudioEngine(),
        extractionService: TestableExtractionService(),
        sessionStorage: _FakeRestoredSessionStorage(
          manualQueue: const [SyncoraTrack(id: 'manual1', title: 'Manual')],
        ),
      );
      restoredController.init();
      await pumpEventQueue(); // deja correr `_restoreSession()` (async, no-await desde `init()`)

      expect(restoredController.state.currentTrack, isNull,
          reason: 'precondición del escenario reportado: nada sonando tras restaurar');
      expect(restoredController.state.manualQueue.map((t) => t.id).toList(), ['manual1'],
          reason: 'precondición del escenario reportado: la manual restaurada no está vacía');

      restoredController.interleaveIntoAutoQueue([
        const SyncoraTrack(id: 'ai1', title: 'AI 1'),
      ]);

      expect(restoredController.state.manualQueue.map((t) => t.id).toList(), ['manual1'],
          reason: 'D-1: intercalar con IA nunca toca/consume la cola manual del usuario');
      expect(restoredController.state.currentTrack, isNull,
          reason: 'D-1: intercalar con IA no debe promover una pista manual a "sonando ahora"');

      restoredController.dispose();
    });

    test('ronda 4: con una cola larga, las sugerencias van al principio, no repartidas en toda la cola', () async {
      final many = List.generate(101, (i) => SyncoraTrack(id: 'a$i', title: 'A$i'));
      await controller.setQueue(many, autoplay: false); // autoQueue = a1..a100
      controller.interleaveIntoAutoQueue([
        const SyncoraTrack(id: 'ai1', title: 'AI 1'),
        const SyncoraTrack(id: 'ai2', title: 'AI 2'),
        const SyncoraTrack(id: 'ai3', title: 'AI 3'),
      ]);
      expect(controller.state.autoQueue.take(9).map((t) => t.id).toList(),
          ['a1', 'a2', 'ai1', 'a3', 'a4', 'ai2', 'a5', 'a6', 'ai3']);
      expect(controller.state.autoQueue.length, 103);
    });

    test('ronda 4: más sugerencias que la mitad de la cola, las sobrantes van al final', () async {
      final three = List.generate(3, (i) => SyncoraTrack(id: 'a$i', title: 'A$i'));
      await controller.setQueue(three, autoplay: false); // autoQueue = a1, a2
      controller.interleaveIntoAutoQueue([
        for (var i = 1; i <= 3; i++) SyncoraTrack(id: 'ai$i', title: 'AI $i'),
      ]);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['a1', 'a2', 'ai1', 'ai2', 'ai3']);
    });

    test('interleaveIntoAutoQueue con autoQueue vacía anexa todas las sugerencias al final', () async {
      await controller.setQueue([testTracks.first], autoplay: false); // autoQueue queda vacía
      controller.interleaveIntoAutoQueue([
        const SyncoraTrack(id: 'ai1', title: 'AI 1'),
        const SyncoraTrack(id: 'ai2', title: 'AI 2'),
      ]);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['ai1', 'ai2']);
    });

    test('interleaveIntoAutoQueue con lista vacía es un no-op', () async {
      await controller.setQueue(testTracks, autoplay: false);
      controller.interleaveIntoAutoQueue(const []);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['track2', 'track3']);
    });

    test('interleaveIntoAutoQueue promueve la primera pista a currentTrack si no había nada sonando', () {
      controller.interleaveIntoAutoQueue([
        const SyncoraTrack(id: 'ai1', title: 'AI 1'),
        const SyncoraTrack(id: 'ai2', title: 'AI 2'),
      ]);
      expect(controller.state.currentTrack?.id, 'ai1');
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['ai2']);
    });
  });

  // Fase 7.A.7: adaptación de _skipSilently (salto offline, Fase 6) al
  // modelo dual — usa un Set<String> de ids de pista ya intentados en vez
  // de índices, ya que las colas ahora se acortan al consumirse.
  group('SyncoraPlayerController — salto silencioso offline (_skipSilently, Fase 7.A)', () {
    late FakeAudioEngine engine;
    late TestableExtractionService extractionService;
    late SyncoraPlayerController controller;
    late SyncoraDatabase db;

    setUp(() {
      engine = FakeAudioEngine();
      extractionService = TestableExtractionService();
      db = SyncoraDatabase(NativeDatabase.memory());
      controller = SyncoraPlayerController(
        engine: engine,
        extractionService: extractionService,
        downloadedTrackDao: db.downloadedTrackDao,
        isConnectedGetter: () => false, // fuerza el camino offline en playCurrent()
      );
      controller.init();
    });

    tearDown(() async {
      controller.dispose();
      await db.close();
    });

    /// Inserta una fila "descargada" (downloadState == 2) para [track].
    Future<void> seedDownloaded(SyncoraTrack track) async {
      await db.downloadedTrackDao.insertOrUpdate(DownloadedTracksCompanion.insert(
        trackId: track.deezerId,
        artistId: 0,
        albumId: 0,
        title: track.title,
        artistName: track.artist,
        albumName: '',
        coverUrl: '',
        localAudioPath: '/fake/${track.id}.mp3',
        durationMs: 1000,
        downloadState: const Value(2),
      ));
    }

    test('no entra en loop infinito cuando ninguna pista está descargada (repeat off)', () async {
      final tracks = [
        const SyncoraTrack(id: 's1', title: 'S1'),
        const SyncoraTrack(id: 's2', title: 'S2'),
        const SyncoraTrack(id: 's3', title: 'S3'),
      ];

      await controller.setQueue(tracks, autoplay: true).timeout(const Duration(seconds: 5));
      await pumpEventQueue();

      expect(controller.state.engine.playing, isFalse);
      expect(controller.state.engine.processingState, AudioProcessingState.idle);
      // P0.2: sin nada reproducible en ninguna cola, currentTrack debe
      // quedar en null (no apuntando a una pista que nunca va a sonar).
      expect(controller.state.currentTrack, isNull);
    });

    test('con repeat-all, se detiene tras una vuelta completa sin encontrar nada descargado', () async {
      final tracks = [
        const SyncoraTrack(id: 'o1', title: 'O1'),
        const SyncoraTrack(id: 'o2', title: 'O2'),
      ];

      controller.setRepeatMode(SyncoraRepeatMode.all);
      await controller.setQueue(tracks, autoplay: true).timeout(const Duration(seconds: 5));
      await pumpEventQueue();

      expect(controller.state.engine.playing, isFalse);
      expect(controller.state.engine.processingState, AudioProcessingState.idle);
      expect(controller.state.currentTrack, isNull);
    });

    // P0.2: la versión anterior consumía la cola MANUAL con _advance() al
    // solo "probar" candidatos offline, violando D-1 (una pista manual sin
    // descargar quedaba eliminada para siempre). Ahora el bucle es de
    // solo-lectura: la manual debe seguir intacta salvo por la pista
    // realmente encontrada y reproducida (y lo que había antes de ella, que
    // sí se descarta correctamente porque nunca sonó).
    test('prioriza la cola manual sobre la automática y no la destruye al buscar un candidato descargado (P0.2)',
        () async {
      final auto1 = const SyncoraTrack(id: 'auto1', title: 'Auto 1');
      final auto2 = const SyncoraTrack(id: 'auto2', title: 'Auto 2');
      final manualNotDownloaded = const SyncoraTrack(id: 'manual_bad', title: 'Manual sin descargar');
      final manualDownloaded = const SyncoraTrack(id: 'manual_good', title: 'Manual descargada');

      await seedDownloaded(manualDownloaded);

      await controller.setQueue([auto1, auto2], autoplay: false);
      controller.addToQueue(manualNotDownloaded);
      controller.addToQueue(manualDownloaded);
      // manualQueue = [manual_bad, manual_good], autoQueue = [auto2]
      // (auto1 es currentTrack tras setQueue).

      await controller.playCurrent().timeout(const Duration(seconds: 5));
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'manual_good',
          reason: 'debe encontrar y reproducir la manual descargada antes de mirar la automática');
      expect(controller.state.manualQueue, isEmpty,
          reason: 'manual_bad (antes del índice encontrado) se descarta porque nunca sonó; '
              'manual_good se consumió al reproducirse');
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['auto2'],
          reason: 'la automática no debe tocarse en absoluto mientras la manual tenga un candidato');
    });
  });

  // Fase 7.B: radio / cola infinita (sin IA, D-10). El disparo vive al final
  // de playCurrent() (vía finally, ver _maybeFetchRadio en el controlador),
  // así que basta con avanzar la reproducción con una autoQueue corta para
  // ejercitarlo — no hace falta instrumentar cada método que toca la cola
  // por separado.
  group('SyncoraPlayerController — radio / cola infinita (Fase 7.B)', () {
    late FakeAudioEngine engine;
    late TestableExtractionService extractionService;
    late FakeRadioService radioService;

    SyncoraPlayerController buildController({bool radioEnabled = true}) {
      return SyncoraPlayerController(
        engine: engine,
        extractionService: extractionService,
        radioService: radioService,
        radioEnabledGetter: () => radioEnabled,
      );
    }

    setUp(() {
      engine = FakeAudioEngine();
      extractionService = TestableExtractionService();
      radioService = FakeRadioService();
    });

    test('se dispara cuando autoQueue queda en <=5 tras un avance y anexa el lote sin tocar manualQueue',
        () async {
      final controller = buildController();
      controller.init();
      addTearDown(controller.dispose);

      radioService.nextBatch = const [
        SyncoraTrack(id: 'radio1', title: 'Radio 1'),
        SyncoraTrack(id: 'radio2', title: 'Radio 2'),
      ];

      final tracks = [
        const SyncoraTrack(id: 'c1', title: 'C1', artistId: 1),
        const SyncoraTrack(id: 'c2', title: 'C2', artistId: 1),
      ]; // current=c1, autoQueue=[c2] (1 <= 5: dispara en el playCurrent de setQueue)

      // setQueue primero: con nada sonando, addToQueue promovería la pista a
      // currentTrack en vez de dejarla en manualQueue (P0.3, ver test de
      // arriba) — se agrega DESPUÉS para aislar el comportamiento "no toca
      // manualQueue" de la radio, no el de promoción.
      await controller.setQueue(tracks, autoplay: true);
      controller.addToQueue(const SyncoraTrack(id: 'manual1', title: 'Manual'));
      await pumpEventQueue();

      expect(radioService.callCount, 1);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['c2', 'radio1', 'radio2'],
          reason: 'el lote se anexa AL FINAL de autoQueue');
      expect(controller.state.manualQueue.map((t) => t.id).toList(), ['manual1'],
          reason: 'la radio nunca toca la cola manual (D-1)');
    });

    test('no dispara si el toggle de Configuración está desactivado', () async {
      final controller = buildController(radioEnabled: false);
      controller.init();
      addTearDown(controller.dispose);

      radioService.nextBatch = const [SyncoraTrack(id: 'radio1', title: 'Radio 1')];
      final tracks = [
        const SyncoraTrack(id: 'c1', title: 'C1', artistId: 1),
        const SyncoraTrack(id: 'c2', title: 'C2', artistId: 1),
      ];

      await controller.setQueue(tracks, autoplay: true);
      await pumpEventQueue();

      expect(radioService.callCount, 0);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['c2']);
    });

    test('no dispara si autoQueue todavía tiene más de 5 pistas', () async {
      final controller = buildController();
      controller.init();
      addTearDown(controller.dispose);

      radioService.nextBatch = const [SyncoraTrack(id: 'radio1', title: 'Radio 1')];
      final tracks = List.generate(
        8,
        (i) => SyncoraTrack(id: 'c$i', title: 'C$i', artistId: 1),
      ); // current=c0, autoQueue tiene 7 pistas (> 5)

      await controller.setQueue(tracks, autoplay: true);
      await pumpEventQueue();

      expect(radioService.callCount, 0);
      expect(controller.state.autoQueue.length, 7);
    });

    test('un fetch ya en curso no dispara uno segundo en paralelo (guard _isFetchingRadio)', () async {
      final controller = buildController();
      controller.init();
      addTearDown(controller.dispose);

      final hold = radioService.holdNextBatch();
      final tracks = [
        const SyncoraTrack(id: 'c1', title: 'C1', artistId: 1),
        const SyncoraTrack(id: 'c2', title: 'C2', artistId: 1),
      ];
      await controller.setQueue(tracks, autoplay: true); // dispara el primer fetch, queda retenido
      await pumpEventQueue();
      expect(radioService.callCount, 1);

      // Otra transición mientras el primer fetch sigue pendiente: no debe
      // disparar un segundo fetch en paralelo.
      await controller.skipToNext();
      await pumpEventQueue();
      expect(radioService.callCount, 1, reason: 'el guard _isFetchingRadio evita fetches concurrentes');

      hold.complete(const [SyncoraTrack(id: 'radioX', title: 'Radio X')]);
      await pumpEventQueue();
    });

    test('un lote que llega tarde tras un cambio de contexto (activeContextId) se descarta en silencio',
        () async {
      final controller = buildController();
      controller.init();
      addTearDown(controller.dispose);

      final hold = radioService.holdNextBatch();
      final tracksA = [
        const SyncoraTrack(id: 'a1', title: 'A1', artistId: 1),
        const SyncoraTrack(id: 'a2', title: 'A2', artistId: 1),
      ];
      await controller.setQueue(tracksA, autoplay: true, activeContextId: 'ctx_a');
      await pumpEventQueue();
      expect(radioService.callCount, 1, reason: 'el primer setQueue ya dispara el fetch (autoQueue=1<=5)');

      // El usuario cambia de contexto ANTES de que el fetch retenido resuelva.
      // (El guard _isFetchingRadio ya bloquearía un segundo disparo de
      // cualquier forma mientras el primero sigue pendiente; se deja
      // autoQueue > 5 aquí para que el escenario sea realista incluso si
      // ese guard cambiara de implementación.)
      final tracksB = [
        const SyncoraTrack(id: 'b1', title: 'B1', artistId: 2),
        const SyncoraTrack(id: 'b2', title: 'B2', artistId: 2),
        const SyncoraTrack(id: 'b3', title: 'B3', artistId: 2),
        const SyncoraTrack(id: 'b4', title: 'B4', artistId: 2),
        const SyncoraTrack(id: 'b5', title: 'B5', artistId: 2),
        const SyncoraTrack(id: 'b6', title: 'B6', artistId: 2),
        const SyncoraTrack(id: 'b7', title: 'B7', artistId: 2),
      ]; // autoQueue queda con 6 pistas (> 5).
      await controller.setQueue(tracksB, autoplay: true, activeContextId: 'ctx_b');
      await pumpEventQueue();

      // Ahora resuelve el fetch viejo, originado para ctx_a.
      hold.complete(const [SyncoraTrack(id: 'stale_radio', title: 'Stale')]);
      await pumpEventQueue();

      expect(
        controller.state.autoQueue.any((t) => t.id == 'stale_radio'),
        isFalse,
        reason: 'el lote se originó para ctx_a; el contexto activo ya es ctx_b, debe descartarse',
      );
      expect(controller.state.activeContextId, 'ctx_b');
    });

    // Revisión independiente de 7.B, bug #1: comparar `activeContextId` no
    // protegía nada en el caso común, porque la mayoría de los `setQueue()`
    // de la app (búsqueda, inicio, artista, track_tile) lo pasan en `null`
    // — `null != null` nunca es verdadero. El fix usa un contador
    // `_contextGeneration` que se incrementa en TODO `setQueue()`, tenga o
    // no `activeContextId`.
    test('un lote que llega tarde tras cambiar de contexto SIN activeContextId (ambos null) también se descarta',
        () async {
      final controller = buildController();
      controller.init();
      addTearDown(controller.dispose);

      final hold = radioService.holdNextBatch();
      final tracksA = [
        const SyncoraTrack(id: 'a1', title: 'A1', artistId: 1),
        const SyncoraTrack(id: 'a2', title: 'A2', artistId: 1),
      ];
      await controller.setQueue(tracksA, autoplay: true); // sin activeContextId (null)
      await pumpEventQueue();
      expect(radioService.callCount, 1);

      // El usuario reproduce otra canción desde búsqueda (también sin
      // activeContextId) ANTES de que el fetch retenido resuelva — el
      // escenario exacto reportado en la revisión.
      final tracksB = [
        const SyncoraTrack(id: 'b1', title: 'B1', artistId: 2),
        const SyncoraTrack(id: 'b2', title: 'B2', artistId: 2),
      ];
      await controller.setQueue(tracksB, autoplay: true); // también sin activeContextId (null)
      await pumpEventQueue();

      hold.complete(const [SyncoraTrack(id: 'stale_radio', title: 'Stale')]);
      await pumpEventQueue();

      expect(
        controller.state.autoQueue.any((t) => t.id == 'stale_radio'),
        isFalse,
        reason: 'con `activeContextId` nulo en ambos setQueue, "null != null" nunca detectaba el '
            'cambio de contexto — el contador de generación sí debe detectarlo',
      );
      expect(controller.state.currentTrack?.id, 'b1');
    });

    // Contraparte del test anterior: el fix no debe ser tan agresivo que
    // descarte lotes válidos al simplemente avanzar dentro del MISMO
    // contexto (_advance()/skipToNext() no incrementan _contextGeneration).
    test('un lote que resuelve mientras se avanza DENTRO del mismo contexto (misma playlist) sí se anexa',
        () async {
      final controller = buildController();
      controller.init();
      addTearDown(controller.dispose);

      final hold = radioService.holdNextBatch();
      final tracks = [
        const SyncoraTrack(id: 'p1', title: 'P1', artistId: 1),
        const SyncoraTrack(id: 'p2', title: 'P2', artistId: 1),
      ];
      await controller.setQueue(tracks, autoplay: true, activeContextId: 'ctx_p');
      await pumpEventQueue();
      expect(radioService.callCount, 1);

      // Avanza dentro de la MISMA playlist (no un setQueue nuevo) mientras
      // el fetch sigue pendiente.
      await controller.skipToNext();
      await pumpEventQueue();

      hold.complete(const [SyncoraTrack(id: 'radio_ok', title: 'Radio OK')]);
      await pumpEventQueue();

      expect(controller.state.autoQueue.any((t) => t.id == 'radio_ok'), isTrue,
          reason: 'avanzar dentro del mismo contexto no debe invalidar un lote en vuelo');
    });

    // Revisión independiente de 7.B, bug #2: faltaba incluir el historial de
    // reproducción en el set de exclusión, así que la radio podía reofrecer
    // una pista que el usuario ya escuchó y dejó atrás.
    // Ronda 3 bis: pulsar "Regenerar cola" dos veces seguidas devolvia el
    // MISMO lote. El set de exclusion se arma con lo que hay en las colas, y
    // regenerar las vacia justo antes de pedir, asi que las sugerencias recien
    // descartadas volvian a estar disponibles (y `DeezerApi` cachea
    // /artist/{id}/radio, con lo que las mismas semillas dan la misma lista).
    test('regenerar dos veces excluye lo que la radio ya habia sugerido', () async {
      radioService.nextBatch = const [
        SyncoraTrack(id: 'r1', title: 'R1', artistId: 9),
        SyncoraTrack(id: 'r2', title: 'R2', artistId: 9),
      ];
      final controller = buildController();
      controller.init();
      addTearDown(controller.dispose);

      await controller.setQueue(
        const [SyncoraTrack(id: 'c1', title: 'C1', artistId: 1)],
        autoplay: true,
      );
      await pumpEventQueue();
      expect(controller.state.autoQueue.map((t) => t.id), containsAll(['r1', 'r2']));

      // El usuario pide otras sugerencias.
      controller.regenerateAutoQueue();
      await pumpEventQueue();

      // El primer intento del disparo nuevo es el que lleva la memoria; si
      // vuelve vacio hay un reintento sin ella, y ese es el que quedaria en
      // `lastExcludeIds`.
      expect(radioService.excludeIdsHistory.length, greaterThanOrEqualTo(2));
      final intentoFiltrado = radioService.excludeIdsHistory[
          radioService.excludeIdsHistory.length - 2];
      expect(intentoFiltrado, contains('r1'));
      expect(intentoFiltrado, contains('r2'));
    });

    test('si no quedan sugerencias nuevas, se permite repetir antes que dejar la cola vacia', () async {
      // La memoria de sugerencias es una preferencia de variedad, no una
      // regla que pueda dejar al usuario sin nada que sonar.
      radioService.nextBatch = const [SyncoraTrack(id: 'r1', title: 'R1', artistId: 9)];
      final controller = buildController();
      controller.init();
      addTearDown(controller.dispose);

      await controller.setQueue(
        const [SyncoraTrack(id: 'c1', title: 'C1', artistId: 1)],
        autoplay: true,
      );
      await pumpEventQueue();
      final trasPrimera = radioService.callCount;

      controller.regenerateAutoQueue();
      await pumpEventQueue();

      expect(radioService.callCount, trasPrimera + 2,
          reason: 'primer intento filtrado (vacio) + reintento permitiendo repetir');
      expect(controller.state.autoQueue.map((t) => t.id), contains('r1'));
    });

    test('el set de exclusión enviado a generateBatch incluye el historial de reproducción', () async {
      final controller = buildController();
      controller.init();
      addTearDown(controller.dispose);

      final tracks = [
        const SyncoraTrack(id: 'h1', title: 'H1', artistId: 1),
        const SyncoraTrack(id: 'h2', title: 'H2', artistId: 1),
        const SyncoraTrack(id: 'h3', title: 'H3', artistId: 1),
      ];
      await controller.setQueue(tracks, autoplay: true); // current=h1, autoQueue=[h2,h3] (2<=5: dispara ya)
      await pumpEventQueue();
      expect(radioService.callCount, 1);

      // Avanzar deja a h1 en el historial; el siguiente disparo de radio
      // debe excluirlo.
      await controller.skipToNext(); // current=h2, history=[h1]
      await pumpEventQueue();

      expect(radioService.lastExcludeIds, isNotNull);
      expect(radioService.lastExcludeIds, contains('h1'),
          reason: 'h1 ya está en el historial (fue reproducida y consumida) — no debe reofrecerse');
    });

    // Revisión independiente de 7.B, bug #3: el toggle de Configuración debe
    // apagar TODO el auto-relleno de autoQueue, no solo _maybeFetchRadio —
    // _tryAutoplay (el mecanismo de Autoplay previo a 7.B, disparado cuando
    // AMBAS colas se agotan del todo) no consultaba el toggle.
    test('el toggle de radio desactivado también apaga el Autoplay de recomendaciones (_tryAutoplay)', () async {
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: extractionService,
        // DeezerApi real, pero el toggle debe cortar ANTES de tocar la red
        // — si esto llegara a hacer una petición real, el test sería lento/
        // flaky; el hecho de que no lo sea confirma que el guard corta a
        // tiempo.
        deezerApi: DeezerApi(),
        radioService: radioService,
        radioEnabledGetter: () => false,
      );
      controller.init();
      addTearDown(controller.dispose);

      await controller.setQueue(
        const [SyncoraTrack(id: 'only1', title: 'Only 1')],
        autoplay: true,
      ); // current=only1, ambas colas quedan vacías, sin repeat-all

      await controller.skipToNext(); // se agotan ambas colas -> intenta Autoplay -> debe abortar por el toggle
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'only1',
          reason: 'sin autoplay, no hay a dónde avanzar: currentTrack se queda como estaba');
      expect(controller.state.engine.playing, isFalse, reason: 'sin nada más que reproducir, el motor se pausa');
    });

    // Revisión independiente de 7.B, bug #5: sin este guard, cada cambio de
    // pista mientras el usuario está offline disparaba 5 peticiones de red
    // condenadas de antemano.
    test('no dispara ningún fetch de radio si el usuario está offline', () async {
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: extractionService,
        radioService: radioService,
        radioEnabledGetter: () => true,
        isConnectedGetter: () => false,
      );
      controller.init();
      addTearDown(controller.dispose);

      final tracks = [
        const SyncoraTrack(id: 'o1', title: 'O1', artistId: 1),
        const SyncoraTrack(id: 'o2', title: 'O2', artistId: 1),
      ];
      await controller.setQueue(tracks, autoplay: true);
      await pumpEventQueue();

      expect(radioService.callCount, 0);
    });
  });

  // Fase 7.C: Auto-Skip inteligente completo (auto-skip lógico, ver
  // docs/plan_fase_7.md). Cubre 7.C.1 (toast), 7.C.2 (marcado gris de
  // sesión, D-21), 7.C.3 (guard de cascada) y 7.C.4 (integración con la cola
  // dual, ya construida/probada en 7.A — acá solo se confirma que un fallo
  // en la cola MANUAL no descoloca la automática). También cubre H-6 (aviso
  // de pausa por error persistente 403/red, que ya funcionaba pero nunca
  // llegaba a la UI).
  group('SyncoraPlayerController — Auto-Skip inteligente (Fase 7.C) + H-6', () {
    late FakeAudioEngine engine;
    late TestableExtractionService extractionService;
    late SyncoraPlayerController controller;

    setUp(() {
      engine = FakeAudioEngine();
      extractionService = TestableExtractionService();
      controller = SyncoraPlayerController(
        engine: engine,
        extractionService: extractionService,
      );
      controller.init();
    });

    tearDown(() {
      controller.dispose();
    });

    test('7.C.1/7.C.2: 1 fallo lógico aislado dispara el aviso logicalSkip, marca la pista '
        'en gris y salta a la siguiente', () async {
      final tracks = [
        const SyncoraTrack(id: 'not_found_track', title: 'Rota'),
        const SyncoraTrack(id: 'track2', title: 'Track 2'),
      ];

      await controller.setQueue(tracks, autoplay: true);

      expect(controller.state.currentTrack?.id, 'track2', reason: 'debe saltar automáticamente');
      expect(controller.state.notice, isNotNull);
      expect(controller.state.notice!.kind, PlayerNoticeKind.logicalSkip);
      expect(controller.state.notice!.message, 'Rota no disponible — saltada');
      expect(controller.state.unavailableTrackIds, contains('not_found_track'),
          reason: '7.C.2/D-21: la pista rota debe quedar marcada de sesión');
      expect(controller.state.unavailableTrackIds.contains('track2'), isFalse,
          reason: 'la pista que sí resolvió no debe marcarse');
    });

    // Ronda 10: antes cortaba al tercer fallo; ahora nunca hay dos saltos
    // automáticos seguidos (pedido del usuario): el segundo fallo pausa.
    test('7.C.3: 2 fallos lógicos seguidos detienen el auto-skip, pausan el motor y disparan '
        'el aviso de guard de cascada', () async {
      final chain = [
        const SyncoraTrack(id: 'bad1', title: 'Bad 1'),
        const SyncoraTrack(id: 'bad2', title: 'Bad 2'),
        const SyncoraTrack(id: 'good', title: 'Good'),
      ];
      extractionService.notFoundIds.addAll(['bad1', 'bad2']);

      await controller.setQueue(chain, autoplay: true);

      expect(controller.state.currentTrack?.id, 'bad2',
          reason: 'se detiene EN la 2da pista fallida, no sigue saltando hacia "good"');
      expect(controller.state.engine.playing, isFalse, reason: 'el motor debe quedar pausado');
      // Revisión de código: `engine.playing` en `isFalse` por sí solo pasa
      // trivialmente si nunca sonó nada (estado inicial). Verificar que
      // pause() se llamó de verdad distingue "se pausó" de "nunca arrancó".
      expect(engine.pauseCallCount, 1, reason: 'el guard debe pausar el motor explícitamente');
      expect(controller.state.notice, isNotNull);
      expect(controller.state.notice!.kind, PlayerNoticeKind.cascadeGuard);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['good'],
          reason: '"good" nunca se toca: el guard corta la cadena antes de llegar a ella');
      expect(controller.state.unavailableTrackIds, containsAll(['bad1', 'bad2']));
    });

    test('7.C.3: resumeAfterCascadeGuard() ("Siguiente") resetea el contador y avanza una vez más',
        () async {
      final chain = [
        const SyncoraTrack(id: 'bad1', title: 'Bad 1'),
        const SyncoraTrack(id: 'bad2', title: 'Bad 2'),
        const SyncoraTrack(id: 'good', title: 'Good'),
      ];
      extractionService.notFoundIds.addAll(['bad1', 'bad2']);
      await controller.setQueue(chain, autoplay: true);
      expect(controller.state.currentTrack?.id, 'bad2'); // guard activo

      await controller.resumeAfterCascadeGuard();

      expect(controller.state.currentTrack?.id, 'good');
      expect(controller.state.engine.playing, isTrue);
    });

    // Revisión de código (bug real, corregido): resumeAfterCascadeGuard()
    // reseteaba el contador ANTES de pasar por el guard de reentrada de
    // skipToNext(). Un segundo tap en "Reintentar" mientras la cascada del
    // primero sigue en vuelo quedaba bloqueado por el guard de
    // _isTransitioning (correcto), PERO ya había reseteado el contador a 0
    // de todos modos — si esa cascada en vuelo ya había acumulado fallos
    // reales (no solo el bad3 original, sino nuevos fallos posteriores al
    // "Reintentar"), ese progreso real se borraba en silencio, dándole a la
    // cascada 3 fallos MÁS de margen de los que le corresponden. Un solo
    // tap (sin nada pendiente) no alcanza para exhibir el bug, porque
    // skipToNext() YA resetea el contador él mismo tras pasar su guard —
    // hace falta que el segundo tap llegue MIENTRAS el contador de la
    // cascada del primero ya es != 0, para que el reset de más sea
    // observable.
    // Ronda 5 (H-R5-2): el guard de "siguiente" ya no se sostiene durante la
    // carga, así que un segundo toque mientras la cascada del primero sigue
    // en vuelo es una intervención nueva del usuario: avanza desde la pista
    // pendiente, la carga vieja se descarta al resolver y el contador vuelve
    // a empezar (lo pidió el usuario, no la cascada).
    test('7.C.3 + H-R5-2: un segundo tap en "Reintentar" con la cascada en vuelo avanza y descarta '
        'la carga vieja', () async {
      final chain = [
        const SyncoraTrack(id: 'bad1', title: 'Bad 1'),
        const SyncoraTrack(id: 'bad2', title: 'Bad 2'),
        const SyncoraTrack(id: 'badA', title: 'Bad A'),
        const SyncoraTrack(id: 'badB', title: 'Bad B'),
        const SyncoraTrack(id: 'badC', title: 'Bad C'),
        const SyncoraTrack(id: 'good', title: 'Good'),
      ];
      extractionService.notFoundIds.addAll(['bad1', 'bad2', 'badA', 'badB', 'badC']);
      await controller.setQueue(chain, autoplay: true);
      expect(controller.state.currentTrack?.id, 'bad2'); // guard activo tras bad1/bad2

      final heldB = extractionService.holdResolution('badB');
      final firstResume = controller.resumeAfterCascadeGuard(); // badA falla -> badB pendiente
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 'badB');

      await controller.resumeAfterCascadeGuard(); // badC falla -> good suena
      heldB.complete(const ExtractionFailure(
        requestId: 'req_badB',
        error: ExtractionError.notFound,
        message: 'Track not found',
      ));
      await firstResume;
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'good',
          reason: 'el fallo tardío de badB es de una pista que el usuario ya dejó atrás: no cuenta ni salta');
      expect(controller.state.engine.playing, isTrue);
      expect(extractionService.extractCount, 6);
    });

    /// Simula reproducción real: el motor avanza [seconds] segundos sonando.
    Future<void> playFor(FakeAudioEngine e, int seconds) async {
      for (var i = 0; i <= seconds; i++) {
        e.emitState(e.currentState.copyWith(
          playing: true,
          processingState: AudioProcessingState.ready,
          position: Duration(seconds: i),
        ));
        await pumpEventQueue();
      }
    }

    // Ronda 10: el contador ya no se repone con una extracción exitosa, sino
    // cuando algo suena de verdad (unos segundos). Una URL que el motor no
    // puede abrir también "se extrae bien", y con el reset en la extracción
    // un error del motor tras otro saltaba en bucle (Pitfall #14).
    // `engine.emitError()` con la pista recién empezada es un fallo del motor
    // al empezar: avanza vía `_onEngineState`, sin pasar por ningún entry
    // point manual (que repondría el contador por su cuenta).
    test('7.C.3: lo que suena de verdad repone el contador: falla, suena, falla al empezar, '
        'salta (no pausa)', () async {
      final chain = [
        const SyncoraTrack(id: 'bad1', title: 'Bad 1'),
        const SyncoraTrack(id: 'good1', title: 'Good 1'),
        const SyncoraTrack(id: 'good2', title: 'Good 2'),
      ];
      extractionService.notFoundIds.add('bad1');

      await controller.setQueue(chain, autoplay: true);
      expect(controller.state.currentTrack?.id, 'good1');

      await playFor(engine, 3);
      engine.emitError();
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'good2',
          reason: 'good1 sonó: el salto de bad1 ya no cuenta y este fallo puede saltar');
      expect(controller.state.notice?.kind, PlayerNoticeKind.logicalSkip);
    });

    test('7.C.3: sin nada sonando entre medio, un fallo del motor tras un salto pausa '
        '(nunca dos saltos seguidos)', () async {
      final chain = [
        const SyncoraTrack(id: 'bad1', title: 'Bad 1'),
        const SyncoraTrack(id: 'good1', title: 'Good 1'),
        const SyncoraTrack(id: 'good2', title: 'Good 2'),
      ];
      extractionService.notFoundIds.add('bad1');

      await controller.setQueue(chain, autoplay: true);
      expect(controller.state.currentTrack?.id, 'good1');

      // good1 "se extrajo bien" pero el motor no la pudo reproducir.
      engine.emitError();
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'good1', reason: 'no salta por segunda vez');
      expect(controller.state.notice?.kind, PlayerNoticeKind.persistentError);
      expect(controller.isPausedAfterEngineError, isTrue);

      // Play la vuelve a intentar.
      final loadsBefore = engine.setUrlCallCount;
      await controller.play();
      await pumpEventQueue();
      expect(engine.setUrlCallCount, loadsBefore + 1);
      expect(controller.state.currentTrack?.id, 'good1');
    });

    // Revisión de código (bug real, corregido): _playCurrentInternal tiene
    // DOS caminos de éxito — extracción online y descarga local. Con la regla
    // de la ronda 10, lo que repone el contador es que suene, venga de donde
    // venga: aquí, de una descarga local.
    test('7.C.3: una descarga local que suena también repone el contador', () async {
      final db = SyncoraDatabase(NativeDatabase.memory());
      final localEngine = FakeAudioEngine();
      final localController = SyncoraPlayerController(
        engine: localEngine,
        extractionService: extractionService,
        downloadedTrackDao: db.downloadedTrackDao,
      );
      localController.init();

      const downloadedTrack = SyncoraTrack(id: 'local_good', title: 'Local Good');
      await db.downloadedTrackDao.insertOrUpdate(DownloadedTracksCompanion.insert(
        trackId: downloadedTrack.deezerId,
        artistId: 0,
        albumId: 0,
        title: downloadedTrack.title,
        artistName: downloadedTrack.artist,
        albumName: '',
        coverUrl: '',
        localAudioPath: '/fake/${downloadedTrack.id}.mp3',
        durationMs: 1000,
        downloadState: const Value(2),
      ));

      final chain = [
        const SyncoraTrack(id: 'bad1', title: 'Bad 1'),
        downloadedTrack,
        const SyncoraTrack(id: 'good_final', title: 'Good Final'),
      ];
      extractionService.notFoundIds.add('bad1');

      await localController.setQueue(chain, autoplay: true).timeout(const Duration(seconds: 5));
      await pumpEventQueue();
      expect(localController.state.currentTrack?.id, 'local_good');

      await playFor(localEngine, 3);
      localEngine.emitError();
      await pumpEventQueue();

      expect(localController.state.currentTrack?.id, 'good_final',
          reason: 'si sonar la descarga local no repusiera el contador, este fallo pausaría');
      expect(localController.state.notice?.kind, isNot(PlayerNoticeKind.cascadeGuard));

      localController.dispose();
      await db.close();
    });

    // Revisión de código (bug real, corregido): skipToPrevious() era el
    // único entry point manual que no reseteaba el contador (setQueue/
    // playFromQueue/skipToNext sí lo hacían). Lo que se prueba acá es que el
    // CONTADOR no arrastre una cascada vieja hacia una sesión de escucha
    // iniciada con "anterior".
    test('7.C.3: skipToPrevious() también resetea el contador — sin esto, retroceder desde un '
        'guard activo y volver a fallar re-dispara el guard con un conteo viejo en vez de '
        'arrancar limpio', () async {
      final chain = [
        const SyncoraTrack(id: 'bad1', title: 'Bad 1'),
        const SyncoraTrack(id: 'bad2', title: 'Bad 2'),
        const SyncoraTrack(id: 'good', title: 'Good'),
      ];
      extractionService.notFoundIds.addAll(['bad1', 'bad2']);
      await controller.setQueue(chain, autoplay: true);
      expect(controller.state.currentTrack?.id, 'bad2'); // guard activo, motor pausado

      // "Anterior" desde el guard: bad2 nunca sonó, así que retrocede de
      // verdad a bad1 y la reintenta. bad1 sigue rota: vuelve a fallar. Con
      // el contador repuesto, ese fallo salta una vez (a bad2); con el
      // contador viejo, pausaría ahí mismo en bad1.
      await controller.skipToPrevious();

      expect(controller.state.currentTrack?.id, 'bad2',
          reason: 'con el reset, el fallo de bad1 salta una vez antes de que bad2 vuelva a pausar');
    });

    test('7.C.4: un fallo lógico en la cola MANUAL no descoloca la automática (D-1 se respeta)',
        () async {
      final auto1 = const SyncoraTrack(id: 'auto1', title: 'Auto 1');
      final auto2 = const SyncoraTrack(id: 'auto2', title: 'Auto 2');
      final manualBad = const SyncoraTrack(id: 'manual_bad', title: 'Manual Rota');
      extractionService.notFoundIds.add('manual_bad');

      await controller.setQueue([auto1, auto2], autoplay: true); // current=auto1, autoQueue=[auto2]
      controller.addToQueue(manualBad); // manualQueue=[manual_bad]

      await controller.skipToNext(); // D-1: la manual precede -> intenta manual_bad, falla, cae a auto2

      expect(controller.state.currentTrack?.id, 'auto2',
          reason: 'tras el fallo de la manual, debe caer en la automática intacta');
      expect(controller.state.currentOrigin, QueueOrigin.auto);
      expect(controller.state.manualQueue, isEmpty,
          reason: 'manual_bad se consumió (se eliminó de SU cola de origen) al fallar');
      expect(controller.state.autoQueue, isEmpty,
          reason: 'auto2 pasó a currentTrack; la automática no perdió nada de más');
      expect(controller.state.unavailableTrackIds, contains('manual_bad'));
    });

    test('H-6: error rateLimited persistente dispara el aviso persistentError, NO marca la pista '
        'en gris ni dispara el toast de auto-skip lógico', () async {
      extractionService.forcedError = ExtractionError.rateLimited;

      await controller.setQueue(
        const [SyncoraTrack(id: 'track1', title: 'Track 1')],
        autoplay: true,
      );

      expect(controller.state.engine.playing, isFalse);
      // Revisión de código: distingue "se pausó de verdad" de "nunca sonó
      // nada" (ver comentario equivalente en el test del guard de cascada).
      expect(engine.pauseCallCount, 1, reason: 'el guard 403/red debe pausar el motor explícitamente');
      expect(controller.state.notice, isNotNull);
      expect(controller.state.notice!.kind, PlayerNoticeKind.persistentError);
      expect(controller.state.notice!.kind, isNot(PlayerNoticeKind.logicalSkip));
      expect(controller.state.unavailableTrackIds, isEmpty,
          reason: 'H-6 es un caso distinto de 7.C: no es un auto-skip, la pista no está rota, '
              'solo pausada');
    });

    test('el skip manual del usuario (skipToNext sin fallo) NO dispara ningún aviso', () async {
      final tracks = [
        const SyncoraTrack(id: 't1', title: 'T1'),
        const SyncoraTrack(id: 't2', title: 'T2'),
      ];
      await controller.setQueue(tracks, autoplay: true);
      await controller.skipToNext();

      expect(controller.state.currentTrack?.id, 't2');
      expect(controller.state.notice, isNull);
      expect(controller.state.unavailableTrackIds, isEmpty);
    });

    test('el salto silencioso offline (_skipSilently) NO dispara ningún aviso ni marca nada en gris',
        () async {
      final db = SyncoraDatabase(NativeDatabase.memory());
      final offlineController = SyncoraPlayerController(
        engine: FakeAudioEngine(),
        extractionService: TestableExtractionService(),
        downloadedTrackDao: db.downloadedTrackDao,
        isConnectedGetter: () => false,
      );
      offlineController.init();

      final tracks = [
        const SyncoraTrack(id: 'off1', title: 'Off 1'),
        const SyncoraTrack(id: 'off2', title: 'Off 2'),
      ];
      await offlineController.setQueue(tracks, autoplay: true).timeout(const Duration(seconds: 5));
      await pumpEventQueue();

      expect(offlineController.state.currentTrack, isNull,
          reason: 'ninguna está descargada: el salto silencioso termina en "nada sonando"');
      expect(offlineController.state.notice, isNull);
      expect(offlineController.state.unavailableTrackIds, isEmpty);

      offlineController.dispose();
      await db.close();
    });
  });

  // Fase 7.D: crossfade entre pistas descargadas/cacheadas localmente
  // (Pitfall #17 — nunca en streaming, solo local-a-local). Estas pruebas
  // verifican la DECISIÓN del controlador (¿corresponde crossfade o la
  // transición normal de siempre?), no el fade en sí — eso se prueba contra
  // `CrossfadeAudioEngine` en `test/features/player/audio_engine/
  // crossfade_audio_engine_test.dart`. Aquí `engine` es un `FakeAudioEngine`
  // plano (sin el wrapper) para aislar la lógica de las 4 condiciones del
  // controlador.
  group('SyncoraPlayerController — crossfade (Fase 7.D)', () {
    late FakeAudioEngine engine;
    late TestableExtractionService extractionService;
    late SyncoraDatabase db;

    Future<void> seedDownloaded(SyncoraTrack track) async {
      await db.downloadedTrackDao.insertOrUpdate(DownloadedTracksCompanion.insert(
        trackId: track.deezerId,
        artistId: 0,
        albumId: 0,
        title: track.title,
        artistName: track.artist,
        albumName: '',
        coverUrl: '',
        localAudioPath: '/fake/${track.id}.mp3',
        durationMs: 1000,
        downloadState: const Value(2),
      ));
    }

    setUp(() {
      engine = FakeAudioEngine();
      extractionService = TestableExtractionService();
      db = SyncoraDatabase(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    SyncoraPlayerController buildController(Duration crossfadeDuration) {
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: extractionService,
        downloadedTrackDao: db.downloadedTrackDao,
        crossfadeDurationGetter: () => crossfadeDuration,
      );
      controller.init();
      return controller;
    }

    test('ronda 5 (H-R5-1): "siguiente" manual con todo descargado -> cambio inmediato, sin crossfade',
        () async {
      final t1 = const SyncoraTrack(id: 't1', title: 'Uno');
      final t2 = const SyncoraTrack(id: 't2', title: 'Dos');
      await seedDownloaded(t1);
      await seedDownloaded(t2);

      final controller = buildController(const Duration(seconds: 4));
      addTearDown(controller.dispose);

      await controller.setQueue([t1, t2], autoplay: true);
      await controller.skipToNext();

      expect(controller.state.currentTrack?.id, 't2');
      expect(engine.crossfadeCallCount, 0);
      expect(engine.lastLocalSourcePath, '/fake/t2.mp3');
    });

    test('fin natural + pista actual y siguiente descargadas -> usa crossfadeToLocalSource, no stop+load+play',
        () async {
      final t1 = const SyncoraTrack(id: 't1', title: 'Uno');
      final t2 = const SyncoraTrack(id: 't2', title: 'Dos');
      await seedDownloaded(t1);
      await seedDownloaded(t2);

      final controller = buildController(const Duration(seconds: 4));
      addTearDown(controller.dispose);

      await controller.setQueue([t1, t2], autoplay: true);
      expect(controller.state.currentTrack?.id, 't1');
      expect(engine.crossfadeCallCount, 0);
      final stopsAfterFirstTrack = engine.stopCallCount;

      // Fin natural de la pista (la posición llega al final).
      engine.emitState(engine.currentState.copyWith(position: const Duration(seconds: 180)));
      await pumpEventQueue();
      engine.triggerCompletion();
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 't2');
      expect(engine.crossfadeCallCount, 1);
      expect(engine.lastCrossfadePath, '/fake/t2.mp3');
      expect(engine.lastCrossfadeDuration, const Duration(seconds: 4));
      expect(engine.stopCallCount, stopsAfterFirstTrack,
          reason: 'el crossfade reemplaza la secuencia stop()+setLocalSource()+play(): no debe haber un stop() extra');
    });

    test('setting en "off" (Duration.zero) -> transición normal, nunca crossfade', () async {
      final t1 = const SyncoraTrack(id: 't1', title: 'Uno');
      final t2 = const SyncoraTrack(id: 't2', title: 'Dos');
      await seedDownloaded(t1);
      await seedDownloaded(t2);

      final controller = buildController(Duration.zero);
      addTearDown(controller.dispose);

      await controller.setQueue([t1, t2], autoplay: true);
      final stopsAfterFirstTrack = engine.stopCallCount;

      await controller.skipToNext();

      expect(controller.state.currentTrack?.id, 't2');
      expect(engine.crossfadeCallCount, 0);
      expect(engine.stopCallCount, greaterThan(stopsAfterFirstTrack),
          reason: 'sin crossfade, la transición normal sí pasa por stop()');
    });

    test('la pista SIGUIENTE no está descargada -> transición normal, nunca crossfade', () async {
      final t1 = const SyncoraTrack(id: 't1', title: 'Uno');
      final t2 = const SyncoraTrack(id: 't2', title: 'Dos (sin descargar)');
      await seedDownloaded(t1);
      // t2 no se descarga: se resolvería por streaming.

      final controller = buildController(const Duration(seconds: 4));
      addTearDown(controller.dispose);

      await controller.setQueue([t1, t2], autoplay: true);
      await controller.skipToNext();

      expect(controller.state.currentTrack?.id, 't2');
      expect(engine.crossfadeCallCount, 0);
    });

    test('la pista ACTUAL vino de streaming -> nunca crossfade, aunque la siguiente sí esté descargada '
        '(Pitfall #17: nunca local-a-streaming ni streaming-a-local)', () async {
      final t1 = const SyncoraTrack(id: 't1', title: 'Uno (streaming)');
      final t2 = const SyncoraTrack(id: 't2', title: 'Dos');
      // t1 no se descarga: se reproduce por streaming (TestableExtractionService
      // resuelve con éxito cualquier id no marcado como forcedError/notFound).
      await seedDownloaded(t2);

      final controller = buildController(const Duration(seconds: 4));
      addTearDown(controller.dispose);

      await controller.setQueue([t1, t2], autoplay: true);
      expect(controller.state.currentTrack?.id, 't1');
      expect(controller.state.engine.playing, isTrue,
          reason: 'condición 4 del crossfade (motor reproduciendo algo) debe cumplirse igual, '
              'para aislar que lo que bloquea acá es la condición 3 (origen local)');

      await controller.skipToNext();

      expect(controller.state.currentTrack?.id, 't2');
      expect(engine.crossfadeCallCount, 0);
    });

    // P0 (revisión de código): el diseño original solo podía crossfade-ar
    // si el usuario tocaba "siguiente" a mano mientras la pista sonaba —
    // nunca en el flujo natural de una playlist, que es el caso de uso
    // principal. Este test cubre exactamente ESO: nadie llama a
    // skipToNext/skipToPrevious/playFromQueue, solo se simulan los ticks
    // de posición que el motor emitiría solo mientras la pista suena.
    test(
        'crossfade PREVENTIVO: se dispara cuando el tiempo restante de la pista actual cae por '
        'debajo de la duración configurada, SIN que el usuario toque nada', () async {
      final t1 = const SyncoraTrack(id: 't1', title: 'Uno');
      final t2 = const SyncoraTrack(id: 't2', title: 'Dos');
      await seedDownloaded(t1);
      await seedDownloaded(t2);

      final controller = buildController(const Duration(seconds: 4));
      addTearDown(controller.dispose);

      await controller.setQueue([t1, t2], autoplay: true);
      expect(controller.state.currentTrack?.id, 't1');
      expect(controller.state.engine.playing, isTrue);
      // FakeAudioEngine.setLocalSource siempre emite duration=180s (ver su
      // definición más arriba en este archivo).
      expect(controller.state.engine.duration, const Duration(seconds: 180));
      expect(engine.crossfadeCallCount, 0);

      // Tick de posición a 176s de 180s -> quedan exactamente 4s, igual al
      // umbral configurado. Nadie llamó a ningún método de skip manual.
      engine.emitState(controller.state.engine.copyWith(position: const Duration(seconds: 176)));
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 't2',
          reason: 'debe avanzar solo, disparado por el propio tick de posición');
      expect(engine.crossfadeCallCount, 1);
      expect(engine.lastCrossfadePath, '/fake/t2.mp3');
      expect(engine.lastCrossfadeDuration, const Duration(seconds: 4));
    });

    test(
        'crossfade PREVENTIVO: no se dispara dos veces para la misma pista (ticks repetidos dentro '
        'de la ventana no duplican el intento)', () async {
      final t1 = const SyncoraTrack(id: 't1', title: 'Uno');
      final t2 = const SyncoraTrack(id: 't2', title: 'Dos');
      await seedDownloaded(t1);
      await seedDownloaded(t2);

      final controller = buildController(const Duration(seconds: 4));
      addTearDown(controller.dispose);

      await controller.setQueue([t1, t2], autoplay: true);

      // Varios ticks seguidos, todos dentro de la ventana de crossfade.
      engine.emitState(controller.state.engine.copyWith(position: const Duration(seconds: 177)));
      await pumpEventQueue();
      engine.emitState(controller.state.engine.copyWith(position: const Duration(seconds: 178)));
      await pumpEventQueue();
      engine.emitState(controller.state.engine.copyWith(position: const Duration(seconds: 179)));
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 't2');
      expect(engine.crossfadeCallCount, 1,
          reason: 'una vez que se avanzó a t2, los ticks siguientes ya no pertenecen a la pista '
              'que disparó el intento original');
    });

    test(
        'crossfade PREVENTIVO: usa como duración real del fade el mínimo entre la configurada y '
        'lo que en verdad queda de la pista saliente', () async {
      final t1 = const SyncoraTrack(id: 't1', title: 'Uno');
      final t2 = const SyncoraTrack(id: 't2', title: 'Dos');
      await seedDownloaded(t1);
      await seedDownloaded(t2);

      // Configurado a 6s, pero al momento del tick solo quedan 2s reales.
      final controller = buildController(const Duration(seconds: 6));
      addTearDown(controller.dispose);

      await controller.setQueue([t1, t2], autoplay: true);
      engine.emitState(controller.state.engine.copyWith(position: const Duration(seconds: 178)));
      await pumpEventQueue();

      expect(engine.crossfadeCallCount, 1);
      expect(engine.lastCrossfadeDuration, const Duration(seconds: 2),
          reason: 'el fade no debe extenderse más allá de lo que realmente queda de la pista '
              'saliente, para no llegar a su EOF natural a mitad del fade');
    });

    // Bug real de pruebas manuales (Windows, crossfade activado): "al
    // terminar una canción salta como 6 canciones". Con solo DOS pistas en la
    // cola el bug era invisible (tras avanzar a t2 no quedaba ninguna
    // siguiente que peekear), por eso ninguno de los tests de arriba lo
    // detectó. Con la cola llena, cada tick de posición que seguía llegando
    // del motor SALIENTE (con su posición ya cerca del EOF) mientras
    // `currentTrack` era la pista nueva disparaba otro crossfade preventivo,
    // encadenando un avance de cola por tick.
    test(
        'crossfade PREVENTIVO: los ticks del motor saliente que siguen llegando DESPUÉS de avanzar '
        'no encadenan más avances (no salta varias pistas de golpe)', () async {
      const tracks = [
        SyncoraTrack(id: 't1', title: 'Uno'),
        SyncoraTrack(id: 't2', title: 'Dos'),
        SyncoraTrack(id: 't3', title: 'Tres'),
        SyncoraTrack(id: 't4', title: 'Cuatro'),
        SyncoraTrack(id: 't5', title: 'Cinco'),
        SyncoraTrack(id: 't6', title: 'Seis'),
      ];
      for (final t in tracks) {
        await seedDownloaded(t);
      }

      final controller = buildController(const Duration(seconds: 4));
      addTearDown(controller.dispose);

      await controller.setQueue(tracks, autoplay: true);
      expect(controller.state.currentTrack?.id, 't1');

      // Tick que dispara el crossfade preventivo hacia t2.
      engine.emitState(controller.state.engine.copyWith(position: const Duration(seconds: 176)));
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 't2');
      expect(engine.crossfadeCallCount, 1);

      // Ticks siguientes con la posición del motor saliente (todavía cerca de
      // su EOF): el ramp de volumen sigue corriendo y el motor no terminó de
      // entregar la pista nueva.
      for (final ms in [176500, 177000, 177500, 178000, 178500, 179000]) {
        engine.emitState(controller.state.engine.copyWith(position: Duration(milliseconds: ms)));
        await pumpEventQueue();
      }

      expect(controller.state.currentTrack?.id, 't2',
          reason: 'un solo avance por transición: los ticks del motor saliente no deben '
              'encadenar más crossfades');
      expect(engine.crossfadeCallCount, 1);
      expect(controller.state.autoQueue.map((t) => t.id).toList(), ['t3', 't4', 't5', 't6'],
          reason: 'la cola solo debe haber perdido la pista a la que se avanzó');
    });

    // Segunda mitad de la cascada: el fin natural de la pista SALIENTE puede
    // llegar mientras el crossfade ya avanzó la cola por su cuenta. Atenderlo
    // sería un segundo avance para la misma transición.
    test(
        'crossfade PREVENTIVO: el fin de pista del motor saliente durante el fade no dispara un '
        'segundo avance', () async {
      const tracks = [
        SyncoraTrack(id: 't1', title: 'Uno'),
        SyncoraTrack(id: 't2', title: 'Dos'),
        SyncoraTrack(id: 't3', title: 'Tres'),
      ];
      for (final t in tracks) {
        await seedDownloaded(t);
      }

      final controller = buildController(const Duration(seconds: 4));
      addTearDown(controller.dispose);

      await controller.setQueue(tracks, autoplay: true);
      engine.emitState(controller.state.engine.copyWith(position: const Duration(seconds: 176)));
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 't2');

      engine.triggerCompletion();
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 't2',
          reason: 'el avance de esta transición ya lo hizo el crossfade al arrancar el fade');
      expect(engine.crossfadeCallCount, 1);
    });

    // El guard de la cascada no puede ser permanente: si quedara pegado, el
    // crossfade preventivo dejaría de funcionar para el resto de la sesión
    // (y `_onComplete` dejaría de avanzar la cola, trabando el reproductor).
    test('crossfade PREVENTIVO: el guard se libera al terminar el fade y la pista siguiente '
        'también puede crossfade-ar', () async {
      const tracks = [
        SyncoraTrack(id: 't1', title: 'Uno'),
        SyncoraTrack(id: 't2', title: 'Dos'),
        SyncoraTrack(id: 't3', title: 'Tres'),
      ];
      for (final t in tracks) {
        await seedDownloaded(t);
      }

      final controller = buildController(const Duration(milliseconds: 200));
      addTearDown(controller.dispose);

      await controller.setQueue(tracks, autoplay: true);
      engine.emitState(
          controller.state.engine.copyWith(position: const Duration(milliseconds: 179850)));
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 't2');
      expect(engine.crossfadeCallCount, 1);

      // Más allá de la duración del fade + el margen de asentamiento.
      await Future<void>.delayed(const Duration(milliseconds: 800));

      engine.emitState(
          controller.state.engine.copyWith(position: const Duration(milliseconds: 179850)));
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 't3');
      expect(engine.crossfadeCallCount, 2);
    });

    test('crossfade PREVENTIVO: con repeat-one no avanza de cola (la pista se repite entera)',
        () async {
      const t1 = SyncoraTrack(id: 't1', title: 'Uno');
      const t2 = SyncoraTrack(id: 't2', title: 'Dos');
      await seedDownloaded(t1);
      await seedDownloaded(t2);

      final controller = buildController(const Duration(seconds: 4));
      addTearDown(controller.dispose);

      await controller.setQueue([t1, t2], autoplay: true);
      controller.setRepeatMode(SyncoraRepeatMode.one);

      engine.emitState(controller.state.engine.copyWith(position: const Duration(seconds: 176)));
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 't1');
      expect(engine.crossfadeCallCount, 0);
    });
  });

  // Fase 7.A.6: esquema nuevo de sesión persistida (currentTrack/currentOrigin
  // + ambas colas + historial). Una sesión en el formato viejo (queue plana +
  // currentIndex) o que no matchee el esquema se descarta por completo.
  group('PlayerSessionData — persistencia de sesión (Fase 7.A)', () {
    test('toJson/fromJson reconstruye currentTrack, currentOrigin, ambas colas e historial', () {
      const t1 = SyncoraTrack(id: 't1', title: 'T1');
      const t2 = SyncoraTrack(id: 't2', title: 'T2');
      const t3 = SyncoraTrack(id: 't3', title: 'T3');
      const session = PlayerSessionData(
        currentTrack: t1,
        currentOrigin: QueueOrigin.manual,
        manualQueue: [t2],
        autoQueue: [t3],
        originalContextTracks: [t1, t2, t3],
        history: [HistoryEntry(t2, QueueOrigin.auto)],
        positionSeconds: 42,
        repeatMode: SyncoraRepeatMode.all,
        shuffle: true,
        activeContextId: 'playlist_1',
      );

      final json = session.toJson();
      final restored = PlayerSessionData.fromJson(json);

      expect(restored, isNotNull);
      expect(restored!.currentTrack?.id, 't1');
      expect(restored.currentOrigin, QueueOrigin.manual);
      expect(restored.manualQueue.map((t) => t.id).toList(), ['t2']);
      expect(restored.autoQueue.map((t) => t.id).toList(), ['t3']);
      expect(restored.originalContextTracks.map((t) => t.id).toList(), ['t1', 't2', 't3']);
      expect(restored.history.length, 1);
      expect(restored.history.first.track.id, 't2');
      expect(restored.history.first.origin, QueueOrigin.auto);
      expect(restored.positionSeconds, 42);
      expect(restored.repeatMode, SyncoraRepeatMode.all);
      expect(restored.shuffle, isTrue);
      expect(restored.activeContextId, 'playlist_1');
    });

    test('una sesión con el formato viejo (queue/currentIndex planos) se descarta sin crashear', () {
      final oldFormatJson = {
        'queue': [
          {'id': 't1', 'title': 'T1'},
        ],
        'currentIndex': 0,
        'positionSeconds': 10,
        'repeatMode': 'off',
        'shuffle': false,
      };

      expect(() => PlayerSessionData.fromJson(oldFormatJson), returnsNormally);
      expect(PlayerSessionData.fromJson(oldFormatJson), isNull);
    });

    test('JSON sin schemaVersion reconocible también se descarta', () {
      expect(PlayerSessionData.fromJson({'schemaVersion': 1, 'manualQueue': [], 'autoQueue': []}), isNull);
      expect(PlayerSessionData.fromJson(<String, dynamic>{}), isNull);
    });

    // P0.5: una entrada de `history` corrupta NO debe tirar la sesión
    // completa — currentTrack, ambas colas y la posición deben sobrevivir,
    // degradando solo el historial a vacío.
    test('una entrada de history corrupta se aísla: currentTrack/colas/posición sobreviven (P0.5)', () {
      final json = {
        'schemaVersion': 2,
        'currentTrack': const SyncoraTrack(id: 't1', title: 'T1').toJson(),
        'currentOrigin': 'auto',
        'manualQueue': [const SyncoraTrack(id: 'm1', title: 'M1').toJson()],
        'autoQueue': [const SyncoraTrack(id: 'a1', title: 'A1').toJson()],
        'originalContextTracks': [const SyncoraTrack(id: 't1', title: 'T1').toJson()],
        // Entrada de historial deliberadamente corrupta (falta 'track', que
        // HistoryEntry.fromJson espera como Map).
        'history': [
          {'origin': 'auto'},
        ],
        'positionSeconds': 77,
        'repeatMode': 'off',
        'shuffle': false,
        'activeContextId': 'playlist_1',
      };

      final restored = PlayerSessionData.fromJson(json);

      expect(restored, isNotNull, reason: 'la sesión completa no debe descartarse por un historial corrupto');
      expect(restored!.currentTrack?.id, 't1');
      expect(restored.manualQueue.map((t) => t.id).toList(), ['m1']);
      expect(restored.autoQueue.map((t) => t.id).toList(), ['a1']);
      expect(restored.positionSeconds, 77);
      expect(restored.history, isEmpty, reason: 'el historial se degrada a vacío, no crashea el resto');
    });

    test('PlayerSessionData serializa y deserializa el volumen correctamente', () {
      const session = PlayerSessionData(
        currentTrack: SyncoraTrack(id: 't1', title: 'T1'),
        currentOrigin: QueueOrigin.auto,
        manualQueue: [],
        autoQueue: [],
        originalContextTracks: [],
        history: [],
        positionSeconds: 30,
        volume: 0.65,
        repeatMode: SyncoraRepeatMode.off,
        shuffle: false,
      );

      final json = session.toJson();
      expect(json['volume'], 0.65);

      final restored = PlayerSessionData.fromJson(json);
      expect(restored, isNotNull);
      expect(restored!.volume, 0.65);
      expect(restored.positionSeconds, 30);
    });
  });

  group('Fallo de carga en el motor: el spinner no puede quedarse girando', () {
    /// El spinner de la UI (mini reproductor, pantalla completa, cabeceras)
    /// se dibuja exactamente con `processingState` en `loading`/`buffering`.
    /// `setUrl` emite `loading` nada mas empezar, asi que cualquier fallo
    /// posterior que no vuelva a emitir dejaba la cancion "cargando" para
    /// siempre, sin aviso y sin salida salvo pulsar "siguiente" -- que es el
    /// sintoma reportado en QA.
    Future<SyncoraPlayerController> playingController(FakeAudioEngine engine) async {
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
        engineLoadTimeout: const Duration(milliseconds: 60),
      );
      controller.init();
      await pumpEventQueue();
      return controller;
    }

    test('si el motor lanza al cargar, el estado sale de loading y avisa', () async {
      final engine = FakeAudioEngine()..throwOnSetUrl = true;
      final controller = await playingController(engine);

      await controller.setQueue(const [SyncoraTrack(id: 'a', title: 'A')]);
      await pumpEventQueue();

      expect(controller.state.engine.processingState, AudioProcessingState.idle);
      expect(controller.state.notice?.kind, PlayerNoticeKind.persistentError);
      controller.dispose();
    });

    test('si la carga del motor nunca completa, el techo de espera la corta', () async {
      final engine = FakeAudioEngine()..stallSetUrl = true;
      final controller = await playingController(engine);

      // `setQueue` espera a `playCurrent()`, asi que al volver el techo de
      // espera ya vencio. Sin el, esta linea no se alcanzaria nunca: el
      // future de carga del motor no completa jamas.
      await controller.setQueue(const [SyncoraTrack(id: 'a', title: 'A')])
          .timeout(const Duration(seconds: 5));
      await pumpEventQueue();

      expect(controller.state.engine.processingState, AudioProcessingState.idle);
      expect(controller.state.notice?.kind, PlayerNoticeKind.persistentError);
      controller.dispose();
    });

    test('una carga colgada NO se reintenta: el motor recibe una unica carga', () async {
      // Regla de §2.1 de correcciones_qa_post_fase_7.md: nada puede volver a
      // escribir en el motor fuera del camino del controlador.
      //
      // Ronda 3 (A3): el controlador SI concede un reintento cuando la carga
      // LANZA (ver el test de abajo), pero nunca cuando se AGOTA EL TECHO DE
      // ESPERA. La diferencia importa: un timeout significa que el future de
      // carga sigue vivo dentro del motor, asi que volver a llamarlo dejaria
      // dos cargas pisandose sobre la misma instancia -- exactamente el fallo
      // que §2.1 documenta. Este test fija esa frontera.
      final engine = FakeAudioEngine()..stallSetUrl = true;
      final controller = await playingController(engine);

      await controller.setQueue(const [SyncoraTrack(id: 'a', title: 'A')]);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await pumpEventQueue();

      expect(engine.setUrlCallCount, 1);
      controller.dispose();
    });

    test('si la carga lanza, se concede exactamente un reintento', () async {
      // Ronda 3 (A3). Sintoma reportado en Android: "Error 'No se pudo
      // iniciar X' en algunas canciones, ponerla de nuevo o dar next lo
      // soluciona". Si repetir la accion arregla el problema, el reintento
      // puede hacerlo el propio camino de reproduccion.
      final engine = FakeAudioEngine()..throwOnSetUrl = true;
      final controller = await playingController(engine);

      await controller.setQueue(const [SyncoraTrack(id: 'a', title: 'A')]);
      await pumpEventQueue();

      // Dos cargas: el intento original y UN reintento. Ni una mas.
      expect(engine.setUrlCallCount, 2);
      expect(controller.state.engine.processingState, AudioProcessingState.idle);
      expect(controller.state.notice?.kind, PlayerNoticeKind.persistentError);
      controller.dispose();
    });

    test('el reintento recupera la reproduccion si el segundo intento funciona', () async {
      final engine = FakeAudioEngine()..throwOnSetUrl = true;
      final controller = await playingController(engine);
      // Solo el primer intento falla: el reintento debe dejar la pista sonando
      // sin que el usuario se entere de nada.
      engine.failSetUrlTimes = 1;

      await controller.setQueue(const [SyncoraTrack(id: 'a', title: 'A')]);
      await pumpEventQueue();

      expect(engine.setUrlCallCount, 2);
      expect(controller.state.engine.processingState, AudioProcessingState.ready);
      expect(controller.state.notice?.kind, isNot(PlayerNoticeKind.persistentError));
      controller.dispose();
    });

    test('tras el fallo, pulsar reproducir rehace la carga desde cero', () async {
      final engine = FakeAudioEngine()..throwOnSetUrl = true;
      final controller = await playingController(engine);

      await controller.setQueue(const [SyncoraTrack(id: 'a', title: 'A')]);
      await pumpEventQueue();
      // Intento original + el reintento automatico de A3.
      expect(engine.setUrlCallCount, 2);

      engine.throwOnSetUrl = false;
      await controller.play();
      await pumpEventQueue();

      expect(engine.setUrlCallCount, 3);
      expect(controller.state.engine.processingState, AudioProcessingState.ready);
      controller.dispose();
    });
  });

  group('Play mientras se prepara otra pista (ronda 14)', () {
    test('play() justo después de setQueue no reanuda la pista anterior en pausa', () async {
      // Reportado: con una canción en pausa, darle play a una playlist sonaba
      // una fracción de segundo la canción pausada. El botón de la cabecera
      // llamaba setQueue(...) sin esperar y luego play(): el play llegaba al
      // motor antes del stop() de la carga nueva y reanudaba la fuente vieja.
      final engine = FakeAudioEngine();
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
      );
      controller.init();
      await pumpEventQueue();

      await controller.setQueue(const [SyncoraTrack(id: 'a', title: 'A')]);
      await pumpEventQueue();
      await controller.pause();
      await pumpEventQueue();
      final oldSource = engine.lastUrl;
      expect(oldSource, isNotNull);
      engine.playedSources.clear();

      final pending = controller.setQueue(const [SyncoraTrack(id: 'b', title: 'B')]);
      await controller.play();
      await pending;
      await pumpEventQueue();

      expect(engine.playedSources, isNot(contains(oldSource)));
      expect(engine.playedSources, isNot(contains(null)));
      expect(controller.state.currentTrack?.id, 'b');
      expect(controller.state.engine.playing, isTrue);
      controller.dispose();
    });
  });

  group('Pausa del usuario y fin de pista espurio (ronda 3 bis)', () {
    test('una completion con el motor parado NO reanuda tras una pausa del usuario', () async {
      // Reportado en Windows: "la musica estaba pausada y de repente se puso
      // play sin que yo interactuara". `media_kit` puede emitir una
      // completion espuria con el motor parado, y atenderla dispara
      // skipToNext(), que reproduce.
      final engine = FakeAudioEngine();
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
      );
      controller.init();
      await controller.setQueue(const [
        SyncoraTrack(id: 'a', title: 'A'),
        SyncoraTrack(id: 'b', title: 'B'),
      ]);
      await pumpEventQueue();

      await controller.pause();
      engine.emitState(controller.state.engine.copyWith(playing: false));
      await pumpEventQueue();

      engine.triggerCompletion();
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'a',
          reason: 'no debe avanzar ni arrancar sola estando en pausa del usuario');
      controller.dispose();
    });

    test('el fin de pista normal sigue avanzando', () async {
      // La otra mitad del contrato: el guard no puede frenar un avance real.
      final engine = FakeAudioEngine();
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
      );
      controller.init();
      await controller.setQueue(const [
        SyncoraTrack(id: 'a', title: 'A'),
        SyncoraTrack(id: 'b', title: 'B'),
      ]);
      await pumpEventQueue();

      engine.triggerCompletion();
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'b');
      controller.dispose();
    });
  });

  group('Restauracion de sesion: contexto de playlist y cola manual', () {
    test('un reinicio conserva la playlist activa, la cola manual y la automatica', () async {
      final storage = RoundTripSessionStorage();
      final first = SyncoraPlayerController(
        engine: FakeAudioEngine(),
        extractionService: TestableExtractionService(),
        sessionStorage: storage,
      );
      first.init();
      await pumpEventQueue();

      await first.setQueue(
        const [
          SyncoraTrack(id: 'p1', title: 'P1'),
          SyncoraTrack(id: 'p2', title: 'P2'),
          SyncoraTrack(id: 'p3', title: 'P3'),
        ],
        autoplay: false,
        activeContextId: 'playlist_42',
      );
      first.addToQueue(const SyncoraTrack(id: 'm1', title: 'Manual 1'));
      first.addToQueue(const SyncoraTrack(id: 'm2', title: 'Manual 2'));
      await pumpEventQueue();
      first.dispose();

      final second = SyncoraPlayerController(
        engine: FakeAudioEngine(),
        extractionService: TestableExtractionService(),
        sessionStorage: storage,
      );
      second.init();
      await pumpEventQueue();

      expect(second.state.activeContextId, 'playlist_42');
      expect(second.state.currentTrack?.id, 'p1');
      expect(second.state.manualQueue.map((t) => t.id).toList(), ['m1', 'm2']);
      expect(second.state.autoQueue.map((t) => t.id).toList(), ['p2', 'p3']);
      expect(
        second.state.originalContextTracks.map((t) => t.id).toList(),
        ['p1', 'p2', 'p3'],
        reason: 'la automatica debe poder regenerarse desde la playlist original',
      );
      second.dispose();
    });
  });

  group('Guardado periodico de la posicion de sesion', () {
    late FakeAudioEngine engine;
    late RoundTripSessionStorage storage;
    late SyncoraPlayerController controller;

    setUp(() async {
      engine = FakeAudioEngine();
      storage = RoundTripSessionStorage();
      controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
        sessionStorage: storage,
      );
      controller.init();
      await pumpEventQueue();
    });

    tearDown(() => controller.dispose());

    test('mientras suena, un tick de posicion persiste la posicion nueva', () async {
      await controller.setQueue(
        const [SyncoraTrack(id: 'a', title: 'A'), SyncoraTrack(id: 'b', title: 'B')],
        autoplay: false,
      );
      await pumpEventQueue();

      // Antes del arreglo la sesion solo se guardaba en eventos discretos:
      // el usuario podia escuchar minutos enteros y lo persistido seguia
      // siendo la posicion del ultimo evento.
      engine.emitState(AudioEngineState.initial.copyWith(
        playing: true,
        position: const Duration(seconds: 97),
        processingState: AudioProcessingState.ready,
      ));
      await pumpEventQueue();

      expect(storage.raw?['positionSeconds'], 97);
    });

    test('en pausa no se dispara ningun guardado periodico', () async {
      await controller.setQueue(
        const [SyncoraTrack(id: 'a', title: 'A')],
        autoplay: false,
      );
      await pumpEventQueue();
      final savesBefore = storage.saveCount;

      engine.emitState(AudioEngineState.initial.copyWith(
        playing: false,
        position: const Duration(seconds: 120),
      ));
      await pumpEventQueue();

      expect(storage.saveCount, savesBefore);
    });
  });

  group('Barra de progreso tras restaurar sesion', () {
    /// El audio ya arrancaba en el segundo correcto (via
    /// `_restoredPositionSeconds`), pero la barra se veia en 0: el motor
    /// sigue emitiendo su estado en reposo (posicion 0, sin reproducir) y
    /// ese tick pisaba la posicion restaurada.
    Future<SyncoraPlayerController> restoredController(
      FakeAudioEngine engine,
      RoundTripSessionStorage storage,
    ) async {
      final first = SyncoraPlayerController(
        engine: FakeAudioEngine(),
        extractionService: TestableExtractionService(),
        sessionStorage: storage,
      );
      first.init();
      await pumpEventQueue();
      await first.setQueue(
        const [SyncoraTrack(id: 'a', title: 'A'), SyncoraTrack(id: 'b', title: 'B')],
        autoplay: false,
      );
      await pumpEventQueue();
      first.dispose();

      // Reescribe la sesion guardada con una posicion avanzada, como la
      // dejaria el guardado periodico al cerrar la app a mitad de cancion.
      storage.raw!['positionSeconds'] = 84;

      final second = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
        sessionStorage: storage,
      );
      second.init();
      await pumpEventQueue();
      return second;
    }

    test('un tick en reposo del motor no devuelve la barra al segundo 0', () async {
      final engine = FakeAudioEngine();
      final controller = await restoredController(engine, RoundTripSessionStorage());
      expect(controller.state.engine.position.inSeconds, 84);

      engine.emitState(AudioEngineState.initial);
      await pumpEventQueue();

      expect(controller.state.engine.position.inSeconds, 84);
      controller.dispose();
    });

    test('en cuanto el motor reproduce de verdad, manda la posicion real', () async {
      final engine = FakeAudioEngine();
      final controller = await restoredController(engine, RoundTripSessionStorage());

      engine.emitState(AudioEngineState.initial.copyWith(
        playing: true,
        position: const Duration(seconds: 85),
      ));
      await pumpEventQueue();

      expect(controller.state.engine.position.inSeconds, 85);
      controller.dispose();
    });

    test('la posicion restaurada no se filtra a la pista siguiente', () async {
      final engine = FakeAudioEngine();
      final controller = await restoredController(engine, RoundTripSessionStorage());
      expect(controller.state.engine.position.inSeconds, 84);

      // Cambiar de pista invalida la ventana (esta atada al id de su duena).
      await controller.playFromQueue(QueueOrigin.auto, 0);
      await pumpEventQueue();

      engine.emitState(AudioEngineState.initial);
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'b');
      expect(controller.state.engine.position, Duration.zero);
      controller.dispose();
    });
  });

  group('Ronda 4: reproductor', () {
    test('H-R4-1: la posicion restaurada no se aplica a la pista siguiente', () async {
      final storage = RoundTripSessionStorage();
      final firstEngine = FakeAudioEngine();
      final first = SyncoraPlayerController(
        engine: firstEngine,
        extractionService: TestableExtractionService(),
        sessionStorage: storage,
      );
      first.init();
      await pumpEventQueue();
      await first.setQueue(const [
        SyncoraTrack(id: 'a', title: 'A'),
        SyncoraTrack(id: 'b', title: 'B'),
      ]);
      await pumpEventQueue();
      firstEngine.emitState(firstEngine.currentState.copyWith(position: const Duration(seconds: 15)));
      await pumpEventQueue();
      await first.pause();
      await pumpEventQueue();
      first.dispose();

      final engine = FakeAudioEngine();
      final second = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
        sessionStorage: storage,
      );
      second.init();
      await pumpEventQueue();
      expect(second.state.currentTrack?.id, 'a');

      await second.skipToNext();
      await pumpEventQueue();

      expect(second.state.currentTrack?.id, 'b');
      expect(engine.lastInitialPosition, isNull, reason: 'B debe empezar desde el principio');
      second.dispose();
    });

    test('H-R4-2: un error del motor en pausa no salta ni reproduce, y play retoma', () async {
      final engine = FakeAudioEngine();
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
      );
      controller.init();
      await controller.setQueue(const [
        SyncoraTrack(id: 'a', title: 'A'),
        SyncoraTrack(id: 'b', title: 'B'),
      ]);
      await pumpEventQueue();
      engine.emitState(engine.currentState.copyWith(position: const Duration(seconds: 40)));
      await controller.pause();
      await pumpEventQueue();
      final playsBefore = engine.playCallCount;

      engine.emitError();
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'a', reason: 'no debe saltar estando en pausa');
      expect(engine.playCallCount, playsBefore, reason: 'no debe reproducir solo');

      await controller.play();
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 'a');
      expect(engine.lastInitialPosition, const Duration(seconds: 40));
      controller.dispose();
    });

    // Ronda 10: en Android, pausar unos minutos y darle play empezaba desde
    // 0. El error de ExoPlayer deja el motor en `error`, y cada tick
    // siguiente del motor (posición, buffer) lo vuelve a publicar: `play()`
    // solo recargaba con `idle`, así que con `error` no hacía nada útil.
    test('ronda 10: tras un error en pausa, aunque el motor siga en error, play retoma en el mismo segundo',
        () async {
      final engine = FakeAudioEngine();
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
      );
      controller.init();
      await controller.setQueue(const [
        SyncoraTrack(id: 'a', title: 'A'),
        SyncoraTrack(id: 'b', title: 'B'),
      ]);
      await pumpEventQueue();
      engine.emitState(engine.currentState.copyWith(position: const Duration(seconds: 40)));
      await controller.pause();
      await pumpEventQueue();

      engine.emitError();
      await pumpEventQueue();
      expect(controller.isPausedAfterEngineError, isTrue,
          reason: 'el SO debe seguir viendo la pista en pausa, con su barra');
      // El motor sigue publicando su estado de error (tick de buffer).
      engine.emitState(engine.currentState.copyWith(bufferedPosition: const Duration(seconds: 90)));
      await pumpEventQueue();
      expect(controller.state.engine.position, const Duration(seconds: 40));

      final loadsBefore = engine.setUrlCallCount;
      await controller.play();
      await pumpEventQueue();
      expect(engine.setUrlCallCount, loadsBefore + 1, reason: 'play recarga la pista');
      expect(engine.lastInitialPosition, const Duration(seconds: 40));
      expect(controller.state.currentTrack?.id, 'a');
      expect(controller.isPausedAfterEngineError, isFalse);
      controller.dispose();
    });

    // Ronda 10: a los 10 min en pausa, SystemUI de Android le manda `stop` a
    // la sesión. El play siguiente (desde el reproductor de "reanudar")
    // empezaba la canción desde 0.
    test('ronda 10: tras un stop del sistema en pausa, play retoma en el mismo segundo', () async {
      final engine = FakeAudioEngine();
      final storage = RoundTripSessionStorage();
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
        sessionStorage: storage,
      );
      controller.init();
      await controller.setQueue(const [
        SyncoraTrack(id: 'a', title: 'A'),
        SyncoraTrack(id: 'b', title: 'B'),
      ]);
      await pumpEventQueue();
      engine.emitState(engine.currentState.copyWith(position: const Duration(seconds: 26)));
      await controller.pause();
      await pumpEventQueue();

      // El motor real vuelve a 0 al soltar la fuente.
      await controller.stop();
      engine.emitState(engine.currentState.copyWith(position: Duration.zero));
      await pumpEventQueue();
      expect(controller.state.engine.position, const Duration(seconds: 26),
          reason: 'la barra sigue mostrando dónde se quedó');
      expect(storage.raw?['positionSeconds'], 26, reason: 'y la sesión guardada también');

      final loadsBefore = engine.setUrlCallCount;
      await controller.play();
      await pumpEventQueue();
      expect(engine.setUrlCallCount, loadsBefore + 1);
      expect(engine.lastInitialPosition, const Duration(seconds: 26));
      expect(controller.state.currentTrack?.id, 'a');
      controller.dispose();
    });

    // Ronda 10: se cae la conexión a mitad de canción. Antes se saltaba a la
    // siguiente y se perdía la que sonaba.
    test('ronda 10: un corte a mitad de canción recarga la misma en el mismo segundo, una vez; '
        'el segundo corte pausa', () async {
      final engine = FakeAudioEngine();
      final unplayable = <String>[];
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
        onUnplayable: (track, reason) => unplayable.add('${track.id}: $reason'),
      );
      controller.init();
      await controller.setQueue(const [
        SyncoraTrack(id: 'a', title: 'A'),
        SyncoraTrack(id: 'b', title: 'B'),
      ]);
      await pumpEventQueue();
      engine.emitState(engine.currentState.copyWith(playing: true, position: const Duration(seconds: 70)));
      await pumpEventQueue();

      final loadsBefore = engine.setUrlCallCount;
      engine.emitError();
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 'a', reason: 'no salta: recarga la misma');
      expect(engine.setUrlCallCount, loadsBefore + 1);
      expect(engine.lastInitialPosition, const Duration(seconds: 70));
      expect(unplayable, isEmpty, reason: 'si la recarga funciona no hay nada que registrar');

      // Vuelve a cortarse antes de que suene nada: ya no se insiste.
      engine.emitState(engine.currentState.copyWith(playing: true, position: const Duration(seconds: 71)));
      engine.emitError();
      await pumpEventQueue();
      expect(controller.state.currentTrack?.id, 'a', reason: 'tampoco salta: pausa');
      expect(controller.state.notice?.kind, PlayerNoticeKind.persistentError);
      expect(unplayable, ['a: Se cortó la reproducción']);
      controller.dispose();
    });

    test('ronda 10: si la carga falla y hay otra en cola, salta una vez y lo registra', () async {
      final engine = FakeAudioEngine()
        ..throwOnSetUrl = true
        ..failSetUrlTimes = 2; // intento + reintento con URL nueva de "a"
      final unplayable = <String>[];
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
        onUnplayable: (track, reason) => unplayable.add(track.id),
      );
      controller.init();
      await pumpEventQueue();

      await controller.setQueue(const [
        SyncoraTrack(id: 'a', title: 'A'),
        SyncoraTrack(id: 'b', title: 'B'),
      ]);
      await pumpEventQueue();

      expect(controller.state.currentTrack?.id, 'b');
      expect(controller.state.engine.processingState, AudioProcessingState.ready);
      expect(controller.state.notice?.kind, PlayerNoticeKind.logicalSkip);
      expect(unplayable, ['a']);
      controller.dispose();
    });

    test('ronda 10: las canciones sin coincidencia quedan registradas con su motivo', () async {
      final extraction = TestableExtractionService()..notFoundIds.add('rota');
      final unplayable = <String>[];
      final controller = SyncoraPlayerController(
        engine: FakeAudioEngine(),
        extractionService: extraction,
        onUnplayable: (track, reason) => unplayable.add('${track.title}: $reason'),
      );
      controller.init();
      await controller.setQueue(const [
        SyncoraTrack(id: 'rota', title: 'Rota'),
        SyncoraTrack(id: 'b', title: 'B'),
      ]);
      await pumpEventQueue();
      expect(unplayable, ['Rota: No se encontró en YouTube']);
      controller.dispose();
    });

    // Ronda 10 (PC): al reabrir la app la barra no se podía arrastrar hasta
    // pulsar play; el motor no tiene nada cargado y el salto se perdía.
    test('ronda 10: arrastrar la barra sin nada cargado fija el segundo desde el que arranca', () async {
      final engine = FakeAudioEngine();
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: TestableExtractionService(),
      );
      controller.init();
      await pumpEventQueue();
      await controller.setQueue(const [SyncoraTrack(id: 'a', title: 'A')], autoplay: false);
      await pumpEventQueue();
      expect(engine.setUrlCallCount, 0);

      await controller.seek(const Duration(seconds: 90));
      await pumpEventQueue();
      expect(controller.state.engine.position, const Duration(seconds: 90));

      await controller.play();
      await pumpEventQueue();
      expect(engine.lastInitialPosition, const Duration(seconds: 90));
      controller.dispose();
    });

    test('H-R4-3: el reintento de carga pide una URL nueva a la extraccion', () async {
      final engine = FakeAudioEngine()
        ..throwOnSetUrl = true
        ..failSetUrlTimes = 1;
      final extraction = TestableExtractionService();
      final controller = SyncoraPlayerController(engine: engine, extractionService: extraction);
      controller.init();
      await pumpEventQueue();

      await controller.setQueue(const [SyncoraTrack(id: 'a', title: 'A')]);
      await pumpEventQueue();

      expect(engine.setUrlCallCount, 2);
      expect(extraction.extractCount, 2, reason: 'el reintento usa una extraccion fresca');
      expect(controller.state.engine.processingState, AudioProcessingState.ready);
      controller.dispose();
    });

    // Ronda 18: YouTube marca algunas sesiones y rechaza (403) todas sus URLs;
    // pedir otra URL con la misma sesión fallaba igual hasta reiniciar la app.
    group('ronda 18: sesión de YouTube marcada (403 también con URL nueva)', () {
      Future<(FakeAudioEngine, TestableExtractionService, SyncoraPlayerController)> start({
        required int failures,
        required Object error,
        List<SyncoraTrack> tracks = const [SyncoraTrack(id: 'a', title: 'A')],
      }) async {
        final engine = FakeAudioEngine()
          ..throwOnSetUrl = true
          ..failSetUrlTimes = failures
          ..setUrlError = error;
        final extraction = TestableExtractionService();
        final controller = SyncoraPlayerController(engine: engine, extractionService: extraction);
        controller.init();
        await pumpEventQueue();
        await controller.setQueue(tracks);
        await pumpEventQueue();
        return (engine, extraction, controller);
      }

      test('renueva la sesión y la misma canción suena', () async {
        for (final error in [MediaKitOpenException('HTTP 403'), Exception('(0) Source error')]) {
          final (engine, extraction, controller) = await start(failures: 2, error: error);
          expect(extraction.resetCount, 1, reason: '$error');
          expect(engine.setUrlCallCount, 3);
          expect(extraction.extractCount, 3, reason: 'la última URL sale de la sesión nueva');
          expect(controller.state.currentTrack?.id, 'a');
          expect(controller.state.engine.processingState, AudioProcessingState.ready);
          controller.dispose();
        }
      });

      test('con una URL nueva que sí abre no toca la sesión', () async {
        final (_, extraction, controller) = await start(failures: 1, error: MediaKitOpenException('HTTP 403'));
        expect(extraction.resetCount, 0);
        controller.dispose();
      });

      test('si sigue fallando no renueva otra vez en la siguiente canción', () async {
        final (engine, extraction, controller) = await start(
          failures: 100,
          error: MediaKitOpenException('HTTP 403'),
          tracks: const [SyncoraTrack(id: 'a', title: 'A'), SyncoraTrack(id: 'b', title: 'B')],
        );
        expect(extraction.resetCount, 1, reason: 'como mucho una renovación por minuto');
        expect(engine.setUrlCallCount, 5, reason: '3 intentos de "a" y 2 de "b"');
        expect(controller.state.currentTrack?.id, 'b', reason: 'un solo salto y se detiene');
        controller.dispose();
      });

      test('un fallo que no es rechazo de YouTube no renueva la sesión', () async {
        final (_, extraction, controller) =
            await start(failures: 2, error: MediaKitOpenException('mpv no abrió el audio en 20 s'));
        expect(extraction.resetCount, 0);
        controller.dispose();
      });
    });
  });

  group('Fase 8.A: motor de extracción roto', () {
    test('pausa sin saltar, quita la marca a la racha y se reanuda sola al recuperarse', () async {
      final engine = FakeAudioEngine();
      final extraction = TestableExtractionService();
      final events = StreamController<EngineEvent>.broadcast();
      final controller = SyncoraPlayerController(
        engine: engine,
        extractionService: extraction,
        engineEvents: events.stream,
      )..init();
      addTearDown(() {
        controller.dispose();
        events.close();
      });

      extraction.notFoundIds.add('bad1');
      extraction.engineBrokenIds.add('t2');
      await controller.setQueue(const [
        SyncoraTrack(id: 'bad1', title: 'B1'),
        SyncoraTrack(id: 't2', title: 'T2'),
        SyncoraTrack(id: 't3', title: 'T3'),
      ], autoplay: true);

      expect(controller.state.currentTrack?.id, 't2', reason: 'no sigue saltando con el motor roto');
      expect(controller.state.notice?.kind, PlayerNoticeKind.engineBroken);
      expect(engine.pauseCallCount, 1);
      expect(controller.state.unavailableTrackIds, isEmpty,
          reason: 'bad1 falló por el motor, no por la canción: se le quita la marca');

      extraction.engineBrokenIds.clear();
      final before = extraction.extractCount;
      events.add(EngineEvent.recovered);
      await pumpEventQueue();

      expect(controller.state.notice?.kind, PlayerNoticeKind.engineRecovered);
      expect(extraction.extractCount, before + 1, reason: 'reintenta la misma pista sola');
      expect(controller.state.currentTrack?.id, 't2');
    });

    test('sin arreglo avisa una vez y no reintenta', () async {
      final extraction = TestableExtractionService()..engineBrokenIds.add('t1');
      final events = StreamController<EngineEvent>.broadcast();
      final controller = SyncoraPlayerController(
        engine: FakeAudioEngine(),
        extractionService: extraction,
        engineEvents: events.stream,
      )..init();
      addTearDown(() {
        controller.dispose();
        events.close();
      });

      await controller.setQueue(const [SyncoraTrack(id: 't1', title: 'T1')], autoplay: true);
      final before = extraction.extractCount;
      events.add(EngineEvent.noFix);
      await pumpEventQueue();

      expect(controller.state.notice?.kind, PlayerNoticeKind.engineNoFix);
      expect(extraction.extractCount, before);
    });
  });
}
