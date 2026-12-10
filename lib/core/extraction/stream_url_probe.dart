import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

/// Resultado de probar una URL de audio antes de entregarla al reproductor.
enum StreamProbeOutcome {
  /// YouTube sirvió el trozo pedido.
  ok,

  /// YouTube la rechazó (401/403/404/410): el reproductor fallaría igual.
  rejected,

  /// No se pudo saber (sin red, timeout, otro código). Se entrega la URL y
  /// decide el reproductor, como antes de la ronda 15.
  inconclusive,
}

/// Ronda 15: una extracción "exitosa" puede traer una URL que YouTube no sirve.
///
/// Medido el 2026-12-09: las URLs de audio del cliente ANDROID_VR dan 403 a la
/// primera petición (el 2026-12-04 todavía servían). Cuando la sesión de
/// YouTube rechaza al cliente ANDROID, la app tomaba la de ANDROID_VR como
/// buena; el reproductor fallaba, se pedía otra URL igual de inútil y la
/// canción se saltaba, una tras otra, hasta reiniciar la app.
///
/// Pide 2 bytes pasado el primer MB (si el archivo es más grande), porque
/// antes estas URLs servían el primer MB y morían después (ronda 10).
class StreamUrlProbe {
  StreamUrlProbe({Dio? dio})
      : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 6),
              receiveTimeout: const Duration(seconds: 6),
              followRedirects: true,
              maxRedirects: 5,
              validateStatus: (_) => true,
              responseType: ResponseType.bytes,
            ));

  final Dio _dio;

  static const int _deepOffset = 1024 * 1024;

  /// El rango a pedir: 2 bytes pasado el primer MB si `clen` (tamaño del
  /// archivo, en la URL) lo permite; si no, los 2 primeros.
  @visibleForTesting
  static String rangeFor(String url) {
    final clen = int.tryParse(Uri.tryParse(url)?.queryParameters['clen'] ?? '');
    if (clen != null && clen > _deepOffset + 2) {
      return 'bytes=$_deepOffset-${_deepOffset + 1}';
    }
    return 'bytes=0-1';
  }

  /// Prueba [url] con las mismas cabeceras que usará el reproductor.
  Future<({StreamProbeOutcome outcome, int? status})> probe(
    String url,
    Map<String, String> headers,
  ) async {
    try {
      final res = await _dio.get<List<int>>(
        url,
        options: Options(headers: {...headers, 'range': rangeFor(url)}),
      );
      final status = res.statusCode;
      return (outcome: outcomeFor(status), status: status);
    } catch (_) {
      return (outcome: StreamProbeOutcome.inconclusive, status: null);
    }
  }

  @visibleForTesting
  static StreamProbeOutcome outcomeFor(int? status) {
    if (status == 200 || status == 206) return StreamProbeOutcome.ok;
    if (status == 401 || status == 403 || status == 404 || status == 410) {
      return StreamProbeOutcome.rejected;
    }
    return StreamProbeOutcome.inconclusive;
  }
}
