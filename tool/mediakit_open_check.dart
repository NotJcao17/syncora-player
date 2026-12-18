// Prueba manual de MediaKitEngine.setUrl con mpv real (ronda 17). Con Syncora cerrada:
// flutter run -d windows --release -t tool/mediakit_open_check.dart --dart-define=URLS=<archivo> --dart-define=OUT=<archivo>
// URLS: primera línea el User-Agent, segunda una URL de audio de YouTube recién extraída.
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:syncora_player/features/player/audio_engine/media_kit_engine.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  const urlFile = String.fromEnvironment('URLS');
  const outFile = String.fromEnvironment('OUT');
  final lines = File(urlFile).readAsLinesSync().where((l) => l.trim().isNotEmpty).toList();
  final ua = lines.first;
  final good = lines[1];
  final bad = good.replaceFirstMapped(RegExp(r'sig=[^&]+'), (_) => 'sig=AAAA');
  final out = StringBuffer();
  final engine = MediaKitEngine();
  Future<void> run(String label, String url, {Duration? start}) async {
    final sw = Stopwatch()..start();
    try {
      await engine.setUrl(url, headers: {'User-Agent': ua}, initialPosition: start);
      await engine.play();
      await Future.delayed(const Duration(seconds: 3));
      out.writeln('$label: abrió en ${sw.elapsedMilliseconds} ms; a los 3 s posición ${engine.position.inMilliseconds} ms');
    } catch (e) {
      out.writeln('$label: lanzó en ${sw.elapsedMilliseconds} ms -> $e');
    }
    await engine.stop();
  }
  await run('buena', good);
  await run('buena desde 128 s', good, start: const Duration(seconds: 128));
  await run('firma alterada (403)', bad);
  await run('buena otra vez', good);
  File(outFile).writeAsStringSync(out.toString());
  exit(0);
}
