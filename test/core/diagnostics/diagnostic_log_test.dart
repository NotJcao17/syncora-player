import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:syncora_player/core/diagnostics/diagnostic_log.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('diag_log_test'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('deja fuera las peticiones de red y las URLs de audio', () {
    expect(DiagnosticLog.shouldKeep('[dartFetch] req: GET https://www.youtube.com/'), isFalse);
    expect(DiagnosticLog.shouldKeep('[Play] cargando https://rr1.googlevideo.com/x'), isFalse);
    expect(DiagnosticLog.shouldKeep('[IsolateJS] Probando cliente Innertube: ANDROID'), isTrue);
  });

  test('anota con hora y conserva la mitad reciente al pasar del tope', () async {
    final file = File('${dir.path}/diag.log');
    final log = DiagnosticLog(file, clock: () => DateTime(2026, 12, 4, 1), maxBytes: 2000);
    for (var i = 0; i < 100; i++) {
      // Sin el temporizador: se escribe a mano.
      log.record('linea $i');
    }
    await log.flush();
    final text = file.readAsStringSync();
    expect(text.length, lessThanOrEqualTo(2000));
    expect(text, contains('linea 99'));
    expect(text, isNot(contains('linea 0\n')));
    expect(text.split('\n').first, startsWith('2026-12-04T01:00:00.000'));
  });
}
