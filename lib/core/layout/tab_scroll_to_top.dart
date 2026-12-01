import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

/// Pestañas de la barra inferior (mismo índice que `AppShell`).
abstract final class AppTab {
  static const int home = 0;
  static const int search = 1;
  static const int library = 2;
}

/// Último toque sobre una pestaña que ya estaba abierta en su raíz (ronda 14):
/// la pantalla de esa pestaña sube hasta arriba, como en Spotify.
///
/// `seq` crece en cada toque para que dos toques seguidos a la misma pestaña
/// cuenten como dos avisos.
typedef TabRetap = ({int tab, int seq});

final tabRetapProvider = StateProvider<TabRetap?>((ref) => null);

/// Avisa que se volvió a tocar [tab] estando ya en su raíz.
void notifyTabRetap(WidgetRef ref, int tab) {
  final prev = ref.read(tabRetapProvider);
  ref.read(tabRetapProvider.notifier).state = (tab: tab, seq: (prev?.seq ?? 0) + 1);
}

/// Da a [builder] un `ScrollController` que sube hasta arriba cuando se
/// vuelve a tocar [tab] en la barra inferior.
class TabScrollToTop extends ConsumerStatefulWidget {
  const TabScrollToTop({super.key, required this.tab, required this.builder});

  final int tab;
  final Widget Function(BuildContext context, ScrollController controller) builder;

  @override
  ConsumerState<TabScrollToTop> createState() => _TabScrollToTopState();
}

class _TabScrollToTopState extends ConsumerState<TabScrollToTop> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _scrollToTop() {
    // Puede haber más de una lista enganchada (cambio de filtro a medio
    // camino): `animateTo` del controlador las mueve todas.
    if (!_controller.hasClients) return;
    _controller.animateTo(0, duration: const Duration(milliseconds: 350), curve: Curves.easeOutCubic);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<TabRetap?>(tabRetapProvider, (prev, next) {
      if (next != null && next.tab == widget.tab && next != prev) _scrollToTop();
    });
    return widget.builder(context, _controller);
  }
}
