import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../storage/app_storage.dart';

/// Registro de diagnóstico del reproductor en un archivo (ronda 15).
///
/// En release los mensajes del reproductor y del motor de extracción no
/// quedaban en ningún lado: el controlador usa `dev.log`, que solo ve
/// DevTools. Así, "al volver a abrir la app ninguna canción carga" no dejó
/// ningún rastro que leer. Este archivo guarda lo último que pasó (cargas,
/// extracciones, errores y cuándo la app pasó a segundo plano o volvió),
/// acotado a [maxBytes] para que nunca crezca.
///
/// Dónde queda:
/// - Windows: `%LOCALAPPDATA%\com.syncora\Syncora Player\logs\syncora_diag.log`.
/// - Android: `/sdcard/Android/data/<paquete>/files/logs/syncora_diag.log`, que
///   se puede bajar con `adb pull` sin que la app sea depurable.
///
/// No guarda URLs de audio ni las peticiones de red una por una (son la
/// mayoría de las líneas y no aportan al diagnóstico).
class DiagnosticLog {
  DiagnosticLog(this.file, {DateTime Function()? clock, this.maxBytes = defaultMaxBytes})
      : _clock = clock ?? DateTime.now;

  static const int defaultMaxBytes = 768 * 1024;

  final File file;
  final int maxBytes;
  final DateTime Function() _clock;
  final List<String> _pending = [];
  Future<void>? _flushing;
  Timer? _flushTimer;

  static DiagnosticLog? _instance;

  /// Líneas que llegan antes de [init] (el reproductor arranca en paralelo).
  static final List<String> _early = [];

  /// Abre el archivo y empieza a anotar. No bloquea el arranque.
  static Future<void> init() async {
    if (_instance != null || kIsWeb) return;
    try {
      Directory? base;
      if (Platform.isAndroid) base = await getExternalStorageDirectory();
      base ??= await appDataDirectory();
      final dir = Directory(p.join(base.path, 'logs'));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final log = DiagnosticLog(File(p.join(dir.path, 'syncora_diag.log')));
      _instance = log;
      log.record('--- Inicio de la app ---');
      for (final line in _early) {
        log._pending.add(line);
      }
      _early.clear();
      WidgetsBinding.instance.addObserver(_LifecycleLogger());
    } catch (e) {
      debugPrint('[DiagnosticLog] No se pudo abrir el registro: $e');
    }
  }

  /// Anota [message] si es útil para diagnosticar (ver [shouldKeep]).
  static void add(String message) {
    if (!shouldKeep(message)) return;
    final log = _instance;
    if (log == null) {
      if (_early.length < 300) _early.add('${DateTime.now().toIso8601String()} $message');
      return;
    }
    log.record(message);
  }

  /// Fuera: cada petición de red (casi todo el volumen) y cualquier URL de
  /// audio de YouTube.
  @visibleForTesting
  static bool shouldKeep(String message) {
    if (message.startsWith('[dartFetch]')) return false;
    if (message.contains('googlevideo.com')) return false;
    return true;
  }

  /// Anota [message] tal cual (sin el filtro de [shouldKeep]).
  void record(String message) {
    _pending.add('${_clock().toIso8601String()} $message');
    _flushTimer ??= Timer(const Duration(seconds: 2), () {
      _flushTimer = null;
      unawaited(flush());
    });
  }

  /// Escribe lo pendiente. Si el archivo pasa de [maxBytes], conserva la
  /// mitad más reciente.
  Future<void> flush() {
    return _flushing ??= _flush().whenComplete(() => _flushing = null);
  }

  Future<void> _flush() async {
    while (_pending.isNotEmpty) {
      final chunk = '${_pending.join('\n')}\n';
      _pending.clear();
      try {
        await file.writeAsString(chunk, mode: FileMode.append, flush: true);
        if (await file.length() > maxBytes) {
          final text = await file.readAsString();
          var cut = text.length - maxBytes ~/ 2;
          final newline = text.indexOf('\n', cut);
          if (newline >= 0) cut = newline + 1;
          await file.writeAsString(text.substring(cut), flush: true);
        }
      } catch (e) {
        debugPrint('[DiagnosticLog] No se pudo escribir: $e');
        return;
      }
    }
  }
}

/// Anota cuándo la app va a segundo plano y cuándo vuelve: el fallo que se
/// investiga aparece justo al volver.
class _LifecycleLogger with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    DiagnosticLog.add('[App] Ciclo de vida: ${state.name}');
  }
}
