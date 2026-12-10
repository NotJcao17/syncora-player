import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:syncora_player/core/extraction/extraction_isolate.dart';
import 'package:syncora_player/core/extraction/stream_url_probe.dart';

/// Responde con [status] y guarda las cabeceras de cada petición.
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.status, {this.throwError = false});

  final int status;
  final bool throwError;
  final List<Map<String, dynamic>> requests = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(Map<String, dynamic>.from(options.headers));
    if (throwError) {
      throw DioException.connectionTimeout(timeout: const Duration(seconds: 6), requestOptions: options);
    }
    return ResponseBody.fromBytes([0, 0], status);
  }

  @override
  void close({bool force = false}) {}
}

StreamUrlProbe _probeWith(_FakeAdapter adapter) {
  final dio = Dio(BaseOptions(validateStatus: (_) => true, responseType: ResponseType.bytes))
    ..httpClientAdapter = adapter;
  return StreamUrlProbe(dio: dio);
}

// Forma real de una URL de ANDROID_VR que dio 403 en el teléfono (2026-12-09).
const _vrUrl = 'https://rr3---sn-x.googlevideo.com/videoplayback?expire=1796884845&itag=140'
    '&mime=audio%2Fmp4&clen=3276333&dur=202.319&c=ANDROID_VR&sig=abc';

void main() {
  group('StreamUrlProbe (ronda 15)', () {
    test('pide 2 bytes pasado el primer MB cuando el archivo es más grande', () {
      expect(StreamUrlProbe.rangeFor(_vrUrl), 'bytes=1048576-1048577');
    });

    test('pide los 2 primeros bytes si el archivo es chico o no dice su tamaño', () {
      expect(StreamUrlProbe.rangeFor('https://x.googlevideo.com/videoplayback?clen=5000'), 'bytes=0-1');
      expect(StreamUrlProbe.rangeFor('https://x.googlevideo.com/videoplayback?itag=18'), 'bytes=0-1');
    });

    test('un 403 de YouTube es una URL rechazada', () async {
      final adapter = _FakeAdapter(403);
      final result = await _probeWith(adapter).probe(_vrUrl, const {'User-Agent': 'com.google.android.youtube/19.29.37'});
      expect(result.outcome, StreamProbeOutcome.rejected);
      expect(result.status, 403);
      // Con las mismas cabeceras que usará el reproductor, más el rango.
      expect(adapter.requests.single['User-Agent'], 'com.google.android.youtube/19.29.37');
      expect(adapter.requests.single['range'], 'bytes=1048576-1048577');
    });

    test('200 y 206 son URLs buenas', () async {
      expect((await _probeWith(_FakeAdapter(206)).probe(_vrUrl, const {})).outcome, StreamProbeOutcome.ok);
      expect((await _probeWith(_FakeAdapter(200)).probe(_vrUrl, const {})).outcome, StreamProbeOutcome.ok);
    });

    test('sin red no se descarta la URL (decide el reproductor)', () async {
      final result = await _probeWith(_FakeAdapter(0, throwError: true)).probe(_vrUrl, const {});
      expect(result.outcome, StreamProbeOutcome.inconclusive);
    });

    test('un 5xx tampoco descarta la URL', () {
      expect(StreamUrlProbe.outcomeFor(503), StreamProbeOutcome.inconclusive);
    });
  });

  group('looksLikeSessionRefusal (ronda 15)', () {
    test('el rechazo de ANDROID sin motivo, como en el teléfono, es de la sesión', () {
      expect(
        ExtractionIsolate.looksLikeSessionRefusal(const [
          'Error: Streaming data not available\n    at <anonymous> (<eval>:42322)\n',
          'Error: Streaming data not available (UNPLAYABLE: The page needs to be reloaded.)',
        ]),
        isTrue,
      );
    });

    test('una URL rechazada al probarla es de la sesión', () {
      expect(
        ExtractionIsolate.looksLikeSessionRefusal(
          ['${ExtractionIsolate.kUrlRejectedMarker} (HTTP 403, cliente ANDROID_VR)'],
        ),
        isTrue,
      );
    });

    test('con motivo (edad, not a bot, WEB) no es la sesión', () {
      expect(
        ExtractionIsolate.looksLikeSessionRefusal(const [
          "Error: Streaming data not available (LOGIN_REQUIRED: Sign in to confirm you're not a bot)",
          'Error: Streaming data not available (LOGIN_REQUIRED: Sign in to confirm your age)',
          'Error: Streaming data not available (UNPLAYABLE: The page needs to be reloaded.)',
        ]),
        isFalse,
      );
      expect(ExtractionIsolate.looksLikeSessionRefusal(const []), isFalse);
    });
  });
}
