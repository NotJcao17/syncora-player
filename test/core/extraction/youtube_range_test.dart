import 'package:flutter_test/flutter_test.dart';
import 'package:syncora_player/core/extraction/youtube_range.dart';

void main() {
  // Ronda 16: las descargas pedían el audio sin `Range` y YouTube las servía a
  // ~32 KB/s. El descargador y el reproductor de Android usan esta función.
  group('withYoutubeRange', () {
    const yt = 'https://rr3---sn-x.googlevideo.com/videoplayback?itag=140&clen=3276333&c=VISIONOS';

    test('a una URL de YouTube le agrega Range desde el inicio', () {
      expect(withYoutubeRange(yt, const {'User-Agent': 'ua'}), {'User-Agent': 'ua', 'Range': 'bytes=0-'});
    });

    test('no pisa una Range que ya venga (en cualquier mayúscula)', () {
      expect(withYoutubeRange(yt, const {'range': 'bytes=5-'}), {'range': 'bytes=5-'});
    });

    test('otras URLs quedan igual', () {
      expect(withYoutubeRange('https://cdnt-preview.dzcdn.net/api/1/abc.mp3', const {}), isEmpty);
    });
  });
}
