// Prueba manual (ronda 17): extrae con el motor real de la app (isolate + puente de red de Dart),
// prueba la URL con HttpClient y la abre con MediaKitEngine (mpv). Con Syncora cerrada:
// flutter run -d windows --release -t tool/extraction_play_check.dart --dart-define=OUT=<archivo>
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:syncora_player/core/extraction/extraction_service.dart';
import 'package:syncora_player/core/extraction/models/extraction_request.dart';
import 'package:syncora_player/core/extraction/models/extraction_result.dart';
import 'package:syncora_player/features/player/audio_engine/media_kit_engine.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  const outFile = String.fromEnvironment('OUT');
  const videoId = String.fromEnvironment('VIDEO', defaultValue: 'PvM79DJ2PmM');
  final out = StringBuffer();
  final service = ExtractionServiceReal();
  final result = await service.extractUrl(videoId, priority: ExtractionPriority.streaming);
  if (result is! ExtractionSuccess) {
    out.writeln('extracción falló: $result');
    File(outFile).writeAsStringSync(out.toString());
    exit(0);
  }
  final url = result.streamUrl;
  final q = Uri.parse(url).queryParameters;
  out.writeln('ip=${q['ip']} c=${q['c']} itag=${q['itag']} clen=${q['clen']} headers=${result.headers}');
  out.writeln('url=$url');
  for (final range in [null, 'bytes=0-', 'bytes=0-1023']) {
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      result.headers.forEach(req.headers.set);
      if (range != null) req.headers.set('range', range);
      final res = await req.close().timeout(const Duration(seconds: 10));
      var got = 0;
      await for (final chunk in res.timeout(const Duration(seconds: 5), onTimeout: (s) => s.close())) {
        got += chunk.length;
        if (got > 2000000) break;
      }
      out.writeln('HttpClient range=$range -> ${res.statusCode} $got B');
    } catch (e) {
      out.writeln('HttpClient range=$range -> $e');
    } finally {
      client.close(force: true);
    }
  }
  final engine = MediaKitEngine();
  final sw = Stopwatch()..start();
  try {
    await engine.setUrl(url, headers: result.headers);
    out.writeln('mpv abrió en ${sw.elapsedMilliseconds} ms');
  } catch (e) {
    out.writeln('mpv lanzó en ${sw.elapsedMilliseconds} ms: $e');
  }
  await engine.stop();
  File(outFile).writeAsStringSync(out.toString());
  exit(0);
}
