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
}
