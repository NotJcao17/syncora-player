import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:syncora_player/core/layout/edge_to_edge_keeper.dart';

void main() {
  // Ronda 16: con el motor de Flutter vivo (audio_service), una ventana nueva
  // de Android viene sin edge-to-edge y la barra de gestos quedaba negra.
  test('vuelve a poner edge-to-edge cada vez que la app vuelve al frente', () {
    var applied = 0;
    final keeper = EdgeToEdgeKeeper(apply: () async => applied++);

    keeper.didChangeAppLifecycleState(AppLifecycleState.inactive);
    keeper.didChangeAppLifecycleState(AppLifecycleState.paused);
    keeper.didChangeAppLifecycleState(AppLifecycleState.detached);
    expect(applied, 0);

    keeper.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(applied, 1);
    keeper.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(applied, 2);
  });
}
