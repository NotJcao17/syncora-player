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

/// Doble toque en "Buscar" de la barra inferior (móvil): abre el buscador con
/// el teclado listo. Guarda cuándo se pidió para que la pantalla de búsqueda
/// lo atienda aunque el segundo toque llegue antes de que termine de montarse.
final searchFocusRequestProvider = StateProvider<DateTime?>((ref) => null);

/// Dos toques a "Buscar" más juntos que esto cuentan como doble toque.
const Duration kSearchDoubleTapWindow = Duration(milliseconds: 450);

/// Recuerda los toques a la barra inferior y avisa [searchFocusRequestProvider]
/// cuando dos seguidos caen en "Buscar". El primer toque no espera a ver si
/// viene otro: navega en el acto, como siempre.
class MobileNavTapTracker {
  MobileNavTapTracker({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  int? _lastTab;
  DateTime? _lastAt;

  /// `true` si este toque completa un doble toque en "Buscar".
  bool register(int tab) {
    final now = _clock();
    final isDouble = tab == AppTab.search &&
        _lastTab == AppTab.search &&
        _lastAt != null &&
        now.difference(_lastAt!) <= kSearchDoubleTapWindow;
    // Tras un doble toque se empieza de cero: un tercer toque no es otro doble.
    _lastTab = isDouble ? null : tab;
    _lastAt = isDouble ? null : now;
    return isDouble;
  }
}
