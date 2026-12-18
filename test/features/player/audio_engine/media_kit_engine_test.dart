import 'package:flutter_test/flutter_test.dart';
import 'package:syncora_player/features/player/audio_engine/media_kit_engine.dart';

void main() {
  // Ronda 17: en Windows un 403 de YouTube llegaba después de que `open()`
  // volviera y la app se quedaba "cargando" para siempre. Estas son las líneas
  // de mpv que deben contar como fallo de carga.
  group('MediaKitEngine.openFailureFromLog', () {
    test('el 403 que dejó la PC cargando sin fin', () {
      expect(MediaKitEngine.openFailureFromLog('https: HTTP error 403 Forbidden'), 'HTTP 403');
    });

    test('otros 4xx y 5xx también', () {
      expect(MediaKitEngine.openFailureFromLog('https: HTTP error 404 Not Found'), 'HTTP 404');
      expect(MediaKitEngine.openFailureFromLog('https: HTTP error 503 Service Unavailable'), 'HTTP 503');
    });

    test('lo demás no es un fallo', () {
      expect(MediaKitEngine.openFailureFromLog('Reading plaintext playlist.'), isNull);
      expect(MediaKitEngine.openFailureFromLog('silence_end: 1.2 | silence_duration: 1.2'), isNull);
      expect(MediaKitEngine.openFailureFromLog('property not found _setProperty(osc, 1)'), isNull);
    });
  });
}
