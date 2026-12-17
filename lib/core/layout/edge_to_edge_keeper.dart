import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Ronda 16: vuelve a poner el modo "hasta el borde" (edge-to-edge) cada vez
/// que la app vuelve al frente en Android.
///
/// `AudioServiceActivity` usa un motor de Flutter guardado que sobrevive a la
/// ventana: si Android la destruye (salir con "atrás", falta de memoria) y la
/// app se vuelve a abrir, la ventana nueva viene sin edge-to-edge. `main` lo
/// ponía una sola vez al arrancar Dart, y Flutter solo vuelve a mandar el
/// estilo de las barras al cambiar de ventana, no el modo. Resultado: la franja
/// de la barra de gestos quedaba negra en vez del color de la barra de la app
/// (que la pinta extendiendo su padding; ver `_MobileNavBar` en `app_shell`).
class EdgeToEdgeKeeper with WidgetsBindingObserver {
  EdgeToEdgeKeeper({Future<void> Function()? apply}) : _apply = apply ?? _defaultApply;

  final Future<void> Function() _apply;

  static Future<void> _defaultApply() => SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _apply();
  }
}
