import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:syncora_player/core/layout/tab_scroll_to_top.dart';

void main() {
  testWidgets('volver a tocar la pestaña sube su lista; otra pestaña no la mueve', (tester) async {
    late WidgetRef widgetRef;
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Consumer(builder: (context, ref, _) {
          widgetRef = ref;
          return TabScrollToTop(
            tab: AppTab.library,
            builder: (context, controller) => PrimaryScrollController(
              controller: controller,
              // Como en Biblioteca: la lista no tiene controlador propio.
              child: ListView.builder(
                primary: true,
                itemCount: 200,
                itemBuilder: (_, i) => SizedBox(height: 60, child: Text('fila $i')),
              ),
            ),
          );
        }),
      ),
    ));

    await tester.drag(find.byType(ListView), const Offset(0, -3000));
    await tester.pumpAndSettle();
    final position = tester.state<ScrollableState>(find.byType(Scrollable)).position;
    expect(position.pixels, greaterThan(1000));

    notifyTabRetap(widgetRef, AppTab.home);
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(1000), reason: 'el aviso de Inicio no mueve Biblioteca');

    notifyTabRetap(widgetRef, AppTab.library);
    await tester.pumpAndSettle();
    expect(position.pixels, 0);

    // Un segundo toque seguido también cuenta.
    await tester.drag(find.byType(ListView), const Offset(0, -2000));
    await tester.pumpAndSettle();
    notifyTabRetap(widgetRef, AppTab.library);
    await tester.pumpAndSettle();
    expect(position.pixels, 0);
  });

  group('doble toque en Buscar', () {
    late DateTime now;
    late MobileNavTapTracker taps;
    setUp(() {
      now = DateTime(2026, 12, 4, 12);
      taps = MobileNavTapTracker(clock: () => now);
    });
    void wait(int ms) => now = now.add(Duration(milliseconds: ms));

    test('dos toques seguidos en Buscar cuentan', () {
      expect(taps.register(AppTab.search), isFalse);
      wait(250);
      expect(taps.register(AppTab.search), isTrue);
    });

    test('desde otra pestaña también: el primero navega, el segundo enfoca', () {
      expect(taps.register(AppTab.home), isFalse);
      wait(2000);
      expect(taps.register(AppTab.search), isFalse);
      wait(300);
      expect(taps.register(AppTab.search), isTrue);
    });

    test('dos toques separados no cuentan', () {
      taps.register(AppTab.search);
      wait(800);
      expect(taps.register(AppTab.search), isFalse);
    });

    test('Inicio y luego Buscar no es doble toque', () {
      taps.register(AppTab.home);
      wait(100);
      expect(taps.register(AppTab.search), isFalse);
    });

    test('un tercer toque seguido no repite el aviso', () {
      taps.register(AppTab.search);
      wait(200);
      expect(taps.register(AppTab.search), isTrue);
      wait(200);
      expect(taps.register(AppTab.search), isFalse);
    });
  });
}
