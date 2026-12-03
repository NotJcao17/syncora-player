// Genera las tarjetas de Wrapped para publicidad, con datos de ejemplo.
//
// Usa la misma `WrappedCard` que la app, así que la imagen sale idéntica a la
// que comparte un usuario; solo cambia el texto de arriba ("Syncora Player"
// en vez de "Tu resumen · 12 meses"). La app no se toca.
//
// Correr en Windows (con la app instalada cerrada):
//   flutter run -d windows -t tool/promo_wrapped.dart --dart-define=OUT=<carpeta>
// Deja wrapped_1_resumen.png, wrapped_2_artistas.png y wrapped_3_canciones.png
// (1080x1920) en esa carpeta y se cierra sola.

import 'dart:io';
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:syncora_player/core/cache/app_image_cache.dart';
import 'package:syncora_player/core/theme/app_theme.dart';
import 'package:syncora_player/features/stats/screens/wrapped_screen.dart';
import 'package:syncora_player/features/stats/stats_models.dart';

const _eyebrow = 'Syncora Player';

// Fotos y portadas de Deezer, como las resuelve la app.
const _dz = 'https://cdn-images.dzcdn.net/images';

const _artists = [
  WrappedItem(title: 'Bruno Mars', imageUrl: '$_dz/artist/90f0b5b11df4f87ee878f38569b5995b/1000x1000-000000-80-0-0.jpg'),
  WrappedItem(title: 'Danny Ocean', imageUrl: '$_dz/artist/0731bb1c0cf5cc3182ecbf1c44886d1f/1000x1000-000000-80-0-0.jpg'),
  WrappedItem(title: 'Twenty One Pilots', imageUrl: '$_dz/artist/2e6d4d494a7b7b2c4bea2ccefad368f5/1000x1000-000000-80-0-0.jpg'),
  WrappedItem(title: 'Måneskin', imageUrl: '$_dz/artist/b5ee25137476918b7660f80529981436/1000x1000-000000-80-0-0.jpg'),
  WrappedItem(title: 'NSQK', imageUrl: '$_dz/artist/a09021c81b1092342d47bcd9a5a6c868/1000x1000-000000-80-0-0.jpg'),
];

const _tracks = [
  WrappedItem(title: 'Guns for Hands', subtitle: 'Twenty One Pilots', imageUrl: '$_dz/cover/b44fcb9ab89663fa6a965958cc48b177/1000x1000-000000-80-0-0.jpg'),
  WrappedItem(title: 'Runaway Baby', subtitle: 'Bruno Mars', imageUrl: '$_dz/cover/5b59dc18e109515420f8237719bd2186/1000x1000-000000-80-0-0.jpg'),
  WrappedItem(title: 'Ciencia Ficción', subtitle: 'NSQK', imageUrl: '$_dz/cover/ffeab32f192f2852f0396ee45c989b06/1000x1000-000000-80-0-0.jpg'),
  WrappedItem(title: 'Qué Más Quieres', subtitle: 'The Warning', imageUrl: '$_dz/cover/fec4f5e59403168725e9805a4ef9d90b/1000x1000-000000-80-0-0.jpg'),
  WrappedItem(title: 'Born With a Broken Heart', subtitle: 'Damiano David', imageUrl: '$_dz/cover/c108930dc8677d33bd7924b00c0d789f/1000x1000-000000-80-0-0.jpg'),
];

const _minutes = 51989;
const _distinctArtists = 962;
const _distinctTracks = 2317;
const _plays = 14592;

/// Mismas tres tarjetas (colores y collage) que arma `buildWrappedCards`.
List<WrappedCardData> _cards() {
  final hero = _artists.first.imageUrl;
  return [
    WrappedCardData(
      eyebrow: _eyebrow,
      colors: const [Color(0xFFD9480F), Color(0xFF5A1A12)],
      layout: WrappedLayout.summary,
      heroImageUrl: hero,
      collage: [hero, for (final t in _tracks.take(2)) t.imageUrl],
      artists: _artists,
      tracks: _tracks,
      totalTime: formatMinutesCount(_minutes * 60000),
      facts: const [
        (label: 'Artistas', value: '$_distinctArtists'),
        (label: 'Canciones', value: '$_distinctTracks'),
        (label: 'Reproducciones', value: '$_plays'),
      ],
    ),
    const WrappedCardData(
      eyebrow: _eyebrow,
      colors: [Color(0xFF0F8B7E), Color(0xFF0A3533)],
      layout: WrappedLayout.artistShowcase,
      artists: _artists,
    ),
    const WrappedCardData(
      eyebrow: _eyebrow,
      colors: [Color(0xFFB45309), Color(0xFF3B1E08)],
      layout: WrappedLayout.trackShowcase,
      tracks: _tracks,
    ),
  ];
}

const _names = ['wrapped_1_resumen', 'wrapped_2_artistas', 'wrapped_3_canciones'];

/// Tamaño lógico de la tarjeta en un teléfono típico; x3 da 1080x1920.
const _cardSize = Size(360, 640);
const _pixelRatio = 3.0;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const _PromoApp());
}

class _PromoApp extends StatefulWidget {
  const _PromoApp();

  @override
  State<_PromoApp> createState() => _PromoAppState();
}

class _PromoAppState extends State<_PromoApp> {
  final _keys = List.generate(3, (_) => GlobalKey());
  final _cardData = _cards();
  String _status = 'Cargando imágenes…';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    final out = const String.fromEnvironment('OUT');
    if (out.isEmpty) {
      setState(() => _status = 'Falta --dart-define=OUT=<carpeta>');
      return;
    }
    final ctx = context;
    final urls = {for (final a in _artists) a.imageUrl, for (final t in _tracks) t.imageUrl};
    await Future.wait([
      for (final u in urls)
        precacheImage(CachedNetworkImageProvider(u, cacheManager: AppImageCache.instance), ctx),
    ]);
    await GoogleFonts.pendingFonts();
    // Que las tarjetas se repinten ya con imágenes y letra cargadas.
    setState(() => _status = 'Exportando…');
    await Future<void>.delayed(const Duration(seconds: 2));
    await WidgetsBinding.instance.endOfFrame;

    await Directory(out).create(recursive: true);
    for (var i = 0; i < _keys.length; i++) {
      final boundary = _keys[i].currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: _pixelRatio);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      final file = File('$out${Platform.pathSeparator}${_names[i]}.png');
      await file.writeAsBytes(bytes!.buffer.asUint8List(), flush: true);
      stdout.writeln('PROMO_OK ${file.path}');
    }
    exit(0);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.darkTheme,
      home: Scaffold(
        body: Column(
          children: [
            Padding(padding: const EdgeInsets.all(8), child: Text(_status)),
            Expanded(
              child: FittedBox(
                child: Row(
                  children: [
                    for (var i = 0; i < _cardData.length; i++)
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: RepaintBoundary(
                          key: _keys[i],
                          child: SizedBox.fromSize(
                            size: _cardSize,
                            child: WrappedCard(data: _cardData[i], radius: 0),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
