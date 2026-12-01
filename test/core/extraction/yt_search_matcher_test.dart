import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:syncora_player/core/extraction/yt_search_matcher.dart';

void main() {
  group('YtSearchMatcher', () {
    test('norm normaliza minúsculas, acentos y signos', () {
      expect(YtSearchMatcher.norm('Canción - Artista (Official Video)!'), equals('cancion artista official video'));
      expect(YtSearchMatcher.norm('Éxito & Más'), equals('exito mas'));
    });

    test('pickBest selecciona candidato con duración cercana y artista coincidente', () {
      final candidates = [
        {
          'videoId': 'vid11111111',
          'title': 'Random Track Cover',
          'author': 'Cover Channel',
          'durationSec': 210,
        },
        {
          'videoId': 'vid22222222',
          'title': 'Daft Punk - One More Time (Official Audio)',
          'author': 'Daft Punk VEVO',
          'durationSec': 320,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Daft Punk',
        title: 'One More Time',
        durationSec: 320,
      );

      expect(best, isNotNull);
      expect(best!.videoId, equals('vid22222222'));
      expect(best.score, greaterThan(100));
    });

    test('pickBest penaliza covers y karaokes', () {
      final candidates = [
        {
          'videoId': 'coverId1234',
          'title': 'Artist - Song (Karaoke Cover)',
          'author': 'Karaoke King',
          'durationSec': 200,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Artist',
        title: 'Song',
        durationSec: 200,
      );

      // Score será negativo por ser karaoke + cover (-160)
      expect(best, isNull);
    });

    test('pickBest retorna null si la lista de candidatos está vacía', () {
      final best = YtSearchMatcher.pickBest(
        [],
        artist: 'Artist',
        title: 'Song',
      );
      expect(best, isNull);
    });
  });

  // C9 — Fase C: cobertura de regresión para el matcher reescrito. Ver
  // docs/plan_buscador_importacion_matcher.md, sección "Fase C", ítem C9,
  // para el checklist completo que agrupa estos tests.

  group('C1: requisito de título rechaza canción equivocada', () {
    test('mismo artista, misma duración exacta, canción distinta -> rechazado', () {
      final candidates = [
        {
          'videoId': 'wrongSong01',
          'title': 'Taylor Swift - Blank Space (Official Video)',
          'author': 'TaylorSwiftVEVO',
          'durationSec': 200,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Taylor Swift',
        title: 'Style',
        durationSec: 200,
      );

      // Duración idéntica y artista confirmado (VEVO) no deben rescatar un
      // candidato cuyo título no comparte ningún token con "Style".
      expect(best, isNull);
    });
  });

  group('C2/C9: el rechazo por término indeseado no depende del tamaño de la lista', () {
    test('karaoke rechazado con N=1', () {
      final candidates = [
        {
          'videoId': 'karaokeOnly1',
          'title': 'Silver Lining (Karaoke Version)',
          'author': 'Karaoke Channel',
          'durationSec': 210,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Test Artist Three',
        title: 'Silver Lining',
        durationSec: 210,
      );

      expect(best, isNull);
    });

    test('el mismo karaoke rechazado con N=5, incluso siendo el primero de la lista', () {
      final candidates = [
        {
          'videoId': 'karaokeFirst',
          'title': 'Silver Lining (Karaoke Version)',
          'author': 'Karaoke Channel',
          'durationSec': 210,
        },
        {'videoId': 'unrelated0001', 'title': 'Some Other Track', 'author': 'Channel A', 'durationSec': 210},
        {'videoId': 'unrelated0002', 'title': 'Totally Different Song', 'author': 'Channel B', 'durationSec': 210},
        {'videoId': 'unrelated0003', 'title': 'Nothing Related Here', 'author': 'Channel C', 'durationSec': 210},
        {'videoId': 'unrelated0004', 'title': 'Another Unrelated Video', 'author': 'Channel D', 'durationSec': 210},
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Test Artist Three',
        title: 'Silver Lining',
        durationSec: 210,
      );
      final top = YtSearchMatcher.pickTopCandidates(
        candidates,
        artist: 'Test Artist Three',
        title: 'Silver Lining',
        durationSec: 210,
      );

      // El bonus de posición (índice 0) no debe rescatar al karaoke: sigue
      // descalificado de plano, y el resto no pasa el filtro de título.
      expect(best, isNull);
      expect(top, isEmpty);
    });
  });

  group('C3: confirmación de artista', () {
    test('canal VEVO concatenado sin espacios confirma al artista', () {
      final candidates = [
        {
          'videoId': 'vevoConcat01',
          'title': 'Taylor Swift - Shake It Off (Official Music Video)',
          'author': 'TaylorSwiftVEVO',
          'durationSec': null,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Taylor Swift',
        title: 'Shake It Off',
        durationSec: null,
      );

      // Sin duración conocida en ningún lado, la aceptación depende
      // enteramente de que "taylorswiftvevo" confirme a "Taylor Swift".
      expect(best, isNotNull);
      expect(best!.artistConfirmed, isTrue);
    });

    test('colaboración "A, B" confirma con solo uno de los dos nombres', () {
      final candidates = [
        {
          'videoId': 'collabMatch1',
          'title': 'Bruno Mars - Uptown Funk (Official Video)',
          'author': 'Bruno Mars',
          'durationSec': 270,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Mark Ronson, Bruno Mars',
        title: 'Uptown Funk',
        durationSec: 270,
      );

      expect(best, isNotNull);
      expect(best!.artistConfirmed, isTrue);
    });

    test('canal "- Topic" suma un bonus de calidad de canal', () {
      final withTopic = YtSearchMatcher.pickBest(
        [
          {
            'videoId': 'topicChannel',
            'title': 'Anthem',
            'author': 'Bruno Mars - Topic',
            'durationSec': 200,
          },
        ],
        artist: 'Bruno Mars',
        title: 'Anthem',
        durationSec: 200,
      );

      final withoutTopic = YtSearchMatcher.pickBest(
        [
          {
            'videoId': 'plainChannel',
            'title': 'Anthem',
            'author': 'Bruno Mars',
            'durationSec': 200,
          },
        ],
        artist: 'Bruno Mars',
        title: 'Anthem',
        durationSec: 200,
      );

      expect(withTopic, isNotNull);
      expect(withoutTopic, isNotNull);
      // Mismo escenario salvo el sufijo "- Topic": la diferencia de score
      // debe ser exactamente el bonus de canal.
      //
      // Este bonus era +30 y subió a +120 a propósito tras el caso
      // "Ladders"/Mac Miller (ver `YtSearchMatcher.channelAuthorityBonus` y
      // el grupo de regresión más abajo). No es un test viejo que se relajó:
      // es la misma invariante ("el sufijo -Topic vale exactamente el bonus
      // de canal") con el peso recalibrado.
      // Ronda 8: el canal con el nombre exacto del artista ya suma
      // `officialChannelBonus`; el "- Topic" vale la diferencia hasta el bono
      // de canal completo.
      expect(
        withTopic!.score - withoutTopic!.score,
        equals(YtSearchMatcher.channelAuthorityBonus - YtSearchMatcher.officialChannelBonus),
      );
    });
  });

  /// Regresión del caso reportado en QA: reproduciendo "Ladders - Mac Miller"
  /// sonó una pista instrumental (`zaas98hALf4`).
  ///
  /// El dato que decide el diagnóstico: ese vídeo se titula literalmente
  /// "Ladders - Mac Miller (Official Audio)". No dice "instrumental",
  /// "karaoke" ni "cover" en ninguna parte, así que **ninguna lista de
  /// términos indeseados podía atraparlo** — la hipótesis de "faltan
  /// penalizaciones por palabra clave" es falsa para este caso. Lo que sí lo
  /// distingue del master real es el canal.
  group('Regresión "Ladders": el master del sello gana al re-subido', () {
    // Duraciones reales, medidas contra las APIs en vivo: Deezer da 287 s para
    // "Ladders" (álbum Swimming) y el master de YouTube Music (`TATXudfgu3E`)
    // da 4:48 = 288 s. El re-subido instrumental dura prácticamente lo mismo,
    // que es justo por qué la duración no lo distingue.
    List<Map<String, dynamic>> ladderCandidates() => [
          // Primero en relevancia de YouTube (bonus de posición máximo) y con
          // el título mejor "vendido".
          {
            'videoId': 'zaas98hALf4',
            'title': 'Ladders - Mac Miller (Official Audio)',
            'author': 'Rap Uploads',
            'durationSec': 287,
          },
          {
            'videoId': 'realLadders',
            'title': 'Ladders',
            'author': 'Mac Miller - Topic',
            'durationSec': 287,
          },
        ];

    test('gana el canal "- Topic" pese a que el otro es primero y dice "Official Audio"', () {
      final best = YtSearchMatcher.pickBest(
        ladderCandidates(),
        artist: 'Mac Miller',
        title: 'Ladders',
        durationSec: 287,
      );

      expect(best, isNotNull);
      expect(best!.videoId, equals('realLadders'));
      expect(best.authoritativeSource, isTrue);
    });

    test('"(Official Audio)" ya no vale más que ser el master del sello', () {
      final ranked = YtSearchMatcher.pickTopCandidates(
        ladderCandidates(),
        artist: 'Mac Miller',
        title: 'Ladders',
        durationSec: 287,
        topN: 5,
      );

      expect(ranked.length, equals(2));
      final impostor = ranked.firstWhere((c) => c.videoId == 'zaas98hALf4');
      final master = ranked.firstWhere((c) => c.videoId == 'realLadders');
      expect(master.score, greaterThan(impostor.score));
      // "official" + "audio" son dos términos, pero suman UN solo bonus.
      expect(impostor.authoritativeSource, isFalse);
    });

    test('un resultado de YouTube Music cuenta como fuente autorizada', () {
      // Ahí el autor llega como nombre de artista, sin sufijo "- Topic": sin
      // la marca `source` el master quedaría indistinguible de una re-subida.
      final best = YtSearchMatcher.pickBest(
        [
          {
            'videoId': 'zaas98hALf4',
            'title': 'Ladders - Mac Miller (Official Audio)',
            'author': 'Rap Uploads',
            'durationSec': 287,
          },
          {
            'videoId': 'ytmusicLadd',
            'title': 'Ladders',
            'author': 'Mac Miller',
            'durationSec': 287,
            'source': 'ytmusic',
          },
        ],
        artist: 'Mac Miller',
        title: 'Ladders',
        durationSec: 287,
      );

      expect(best, isNotNull);
      expect(best!.videoId, equals('ytmusicLadd'));
      expect(best.authoritativeSource, isTrue);
    });

    test('un backing track que SÍ se declara sigue descalificado de plano', () {
      final best = YtSearchMatcher.pickBest(
        [
          {
            'videoId': 'backingTrk1',
            'title': 'Mac Miller - Ladders (Backing Track)',
            'author': 'Mac Miller - Topic',
            'durationSec': 287,
          },
        ],
        artist: 'Mac Miller',
        title: 'Ladders',
        durationSec: 287,
      );

      expect(best, isNull);
    });
  });

  group('C4: términos indeseados — exención simétrica y guardas de substring', () {
    test('título esperado con "Live" no descalifica a un candidato con "Live"', () {
      final candidates = [
        {
          'videoId': 'legitLive001',
          'title': 'Artist - Song (Live)',
          'author': 'Artist',
          'durationSec': 200,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Artist',
        title: 'Song (Live)',
        durationSec: 200,
      );

      expect(best, isNotNull);
    });

    test('título esperado con "Remix" no descalifica a un candidato con "Remix"', () {
      final candidates = [
        {
          'videoId': 'legitRemix01',
          'title': 'Artist - Song (Remix) [Official Audio]',
          'author': 'Artist',
          'durationSec': 200,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Artist',
        title: 'Song (Remix)',
        durationSec: 200,
      );

      expect(best, isNotNull);
    });

    test('"Undercover Martyn" no dispara "cover" (límite de palabra, no substring)', () {
      final candidates = [
        {
          'videoId': 'undercoverM1',
          'title': 'Two Door Cinema Club - Undercover Martyn',
          'author': 'Two Door Cinema Club',
          'durationSec': 203,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Two Door Cinema Club',
        title: 'Undercover Martyn',
        durationSec: 203,
      );

      expect(best, isNotNull);
    });

    test('"Coverdale" no dispara "cover" (límite de palabra, no substring)', () {
      final candidates = [
        {
          'videoId': 'coverdale001',
          'title': 'Whitesnake - Here I Go Again (Coverdale Version) [Official Audio]',
          'author': 'Whitesnake',
          'durationSec': 333,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Whitesnake',
        title: 'Here I Go Again',
        durationSec: 333,
      );

      expect(best, isNotNull);
    });

    test('"Chain Reaction" como título real no dispara "reaction" (exención simétrica)', () {
      final candidates = [
        {
          'videoId': 'chainReact01',
          'title': 'Diana Ross - Chain Reaction (Official Video)',
          'author': 'Diana Ross',
          'durationSec': 227,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Diana Ross',
        title: 'Chain Reaction',
        durationSec: 227,
      );

      expect(best, isNotNull);
    });

    test('"Trailer Trash" como título real no dispara "trailer" (exención simétrica)', () {
      final candidates = [
        {
          'videoId': 'trailerTrsh1',
          'title': 'Cracker - Trailer Trash (Official Audio)',
          'author': 'Cracker',
          'durationSec': 195,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Cracker',
        title: 'Trailer Trash',
        durationSec: 195,
      );

      expect(best, isNotNull);
    });
  });

  group('C7: robustez de durationSec (null, 0 y double)', () {
    // Score esperado cuando el bloque de duración se salta por completo
    // (porque durationSec esperado es null o 0): solo cuenta título (100%
    // de solape de un único token -> 60) + artistConfirmed (+50) + bonus de
    // posición en índice 0 (+10) = 120. Si el viejo bug (-50 a todos cuando
    // durationSec era 0) siguiera presente, el score sería 70.
    // Ronda 8: + el bono de canal oficial, porque el autor es exactamente el
    // artista.
    const expectedScoreNoDurationBlock = 120 + YtSearchMatcher.officialChannelBonus;

    test('durationSec esperado null no aplica penalización -50 ni cuenta como "en rango"', () {
      final candidates = [
        {
          'videoId': 'durNullCase1',
          'title': 'Wonderland',
          'author': 'Artist',
          'durationSec': 999, // muy distinta; no debe importar, el bloque se salta
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Artist',
        title: 'Wonderland',
        durationSec: null,
      );

      expect(best, isNotNull);
      expect(best!.score, equals(expectedScoreNoDurationBlock));
    });

    test('durationSec esperado 0 (fallback de Deezer) se comporta igual que null', () {
      final candidates = [
        {
          'videoId': 'durZeroCase1',
          'title': 'Wonderland',
          'author': 'Artist',
          'durationSec': 999,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Artist',
        title: 'Wonderland',
        durationSec: 0,
      );

      expect(best, isNotNull);
      expect(best!.score, equals(expectedScoreNoDurationBlock));
    });

    test('durationSec del candidato en 0 tampoco cuenta como "en rango" ni aplica penalización', () {
      final candidates = [
        {
          'videoId': 'durZeroCand1',
          'title': 'Wonderland',
          'author': 'Artist',
          'durationSec': 0,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Artist',
        title: 'Wonderland',
        durationSec: 200,
      );

      expect(best, isNotNull);
      expect(best!.score, equals(expectedScoreNoDurationBlock));
    });

    test('durationSec null/0 sin artista confirmado no pasa el umbral de aceptación', () {
      final candidates = [
        {
          'videoId': 'durNullNoArt',
          'title': 'Wonderland',
          'author': 'Completely Unrelated Uploader',
          'durationSec': null,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Artist',
        title: 'Wonderland',
        durationSec: null,
      );

      expect(best, isNull);
    });

    test('durationSec como double (JSON) no lanza y se trata igual que int', () {
      final candidates = [
        {
          'videoId': 'durAsDouble1',
          'title': 'Echoes',
          'author': 'Test Artist Two',
          'durationSec': 210.0,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Test Artist Two',
        title: 'Echoes',
        durationSec: 210,
      );

      expect(best, isNotNull);
      expect(best!.durationSec, equals(210));
    });
  });

  group('norm(): scripts no latinos se preservan', () {
    test('coreano, japonés y cirílico no se vacían al normalizar', () {
      expect(YtSearchMatcher.norm('봄날!'), equals('봄날'));
      expect(YtSearchMatcher.norm('ラブストーリーは突然に'), isNotEmpty);
      expect(YtSearchMatcher.norm('Любовь Это!'), equals('любовь это'));
    });

    test('título coreano hace round-trip completo contra un candidato equivalente', () {
      final candidates = [
        {
          'videoId': 'koreanTitle1',
          'title': '방탄소년단 봄날 (Official MV)',
          'author': '방탄소년단',
          'durationSec': 100,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: '방탄소년단',
        title: '봄날',
        durationSec: 100,
      );

      expect(best, isNotNull);
      expect(best!.artistConfirmed, isTrue);
    });
  });

  group('Frontera del umbral: solapamiento de título (50%)', () {
    test('exactamente 50% de solape pasa el filtro de título', () {
      final candidates = [
        {
          'videoId': 'overlap50pct',
          'title': 'TestArtist One Two Official Audio',
          'author': 'TestArtist',
          'durationSec': 200,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'TestArtist',
        title: 'One Two Three Four',
        durationSec: 200,
      );

      expect(best, isNotNull);
    });

    test('justo por debajo del 50% de solape (25%) es rechazado', () {
      final candidates = [
        {
          'videoId': 'overlap25pct',
          'title': 'TestArtist One Official Audio',
          'author': 'TestArtist',
          'durationSec': 200,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'TestArtist',
        title: 'One Two Three Four',
        durationSec: 200,
      );

      expect(best, isNull);
    });
  });

  group('Frontera del umbral: tolerancia de duración (20s)', () {
    test('diff de 20s cuenta como "en rango" y es aceptado sin artista confirmado', () {
      final candidates = [
        {
          'videoId': 'durDiff20sec',
          'title': 'Wonderland2',
          'author': 'Completely Different Uploader',
          'durationSec': 220,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Unrelated Artist Name',
        title: 'Wonderland2',
        durationSec: 200,
      );

      expect(best, isNotNull);
    });

    test('diff de 21s ya no cuenta como "en rango" y sin artista confirmado es rechazado', () {
      final candidates = [
        {
          'videoId': 'durDiff21sec',
          'title': 'Wonderland2',
          'author': 'Completely Different Uploader',
          'durationSec': 221,
        },
      ];

      final best = YtSearchMatcher.pickBest(
        candidates,
        artist: 'Unrelated Artist Name',
        title: 'Wonderland2',
        durationSec: 200,
      );

      expect(best, isNull);
    });

    test('diff > 30s aplica la penalización -50 solo cuando ambas duraciones son reales', () {
      // Con artistConfirmed=true el candidato igual se acepta (evidencia
      // positiva vía artista), pero el score debe reflejar la penalización.
      final penalized = YtSearchMatcher.pickBest(
        [
          {
            'videoId': 'penaltyDiff40',
            'title': 'Skylight',
            'author': 'Contrast Artist',
            'durationSec': 240, // diff = 40 > 30
          },
        ],
        artist: 'Contrast Artist',
        title: 'Skylight',
        durationSec: 200,
      );

      final noBonusNoPenalty = YtSearchMatcher.pickBest(
        [
          {
            'videoId': 'noPenaltyD25',
            'title': 'Skylight',
            'author': 'Contrast Artist',
            'durationSec': 225, // diff = 25, entre 20 y 30: ni bonus ni penalización
          },
        ],
        artist: 'Contrast Artist',
        title: 'Skylight',
        durationSec: 200,
      );

      expect(penalized, isNotNull);
      expect(noBonusNoPenalty, isNotNull);
      // title(60) + artistConfirmed(50) + posición(10) = 120 de base en ambos;
      // el de diff=40 resta 50 adicionales por la penalización.
      // Ronda 8: los dos con el bono de canal oficial (autor = artista).
      expect(noBonusNoPenalty!.score, equals(120 + YtSearchMatcher.officialChannelBonus));
      expect(penalized!.score, equals(70 + YtSearchMatcher.officialChannelBonus));
    });
  });

  group('C12: pase relajado como último recurso (caso real de tema de nicho)', () {
    // Caso reportado en vivo: "Sofia Giusti - Antes De Que Salga El Sol".
    // El upload existe pero el canal no lleva el nombre del artista y la
    // duración no viene en los resultados de búsqueda, así que no hay
    // corroboración posible: el pase estricto lo rechazaba y la pista
    // terminaba en `notFound` -> auto-skip, sin forma de reproducirla.
    final nicheCandidates = <Map<String, dynamic>>[
      {
        'videoId': 'nicheUpload1',
        'title': 'Antes De Que Salga El Sol',
        'author': 'Canal Random De Musica',
        'durationSec': null,
      },
    ];

    test('estricto rechaza: sin duración ni artista confirmado no hay corroboración', () {
      final best = YtSearchMatcher.pickBest(
        nicheCandidates,
        artist: 'Sofia Giusti',
        title: 'Antes De Que Salga El Sol',
        durationSec: 166,
      );
      expect(best, isNull);
    });

    test('relajado lo acepta: el título coincide al 100%', () {
      final best = YtSearchMatcher.pickBest(
        nicheCandidates,
        artist: 'Sofia Giusti',
        title: 'Antes De Que Salga El Sol',
        durationSec: 166,
        relaxed: true,
      );
      expect(best, isNotNull);
      expect(best!.videoId, equals('nicheUpload1'));
      expect(best.artistConfirmed, isFalse);
    });

    test('relajado NO acepta karaokes/covers: relajar no es rendirse', () {
      final best = YtSearchMatcher.pickBest(
        [
          {
            'videoId': 'karaokeNiche',
            'title': 'Antes De Que Salga El Sol (Karaoke)',
            'author': 'Canal De Karaoke',
            'durationSec': null,
          },
        ],
        artist: 'Sofia Giusti',
        title: 'Antes De Que Salga El Sol',
        durationSec: 166,
        relaxed: true,
      );
      expect(best, isNull);
    });

    test('relajado exige MÁS título que el estricto (70% vs 50%)', () {
      // 3 de 6 tokens = 50%: pasa el estricto (con corroboración de
      // duración), pero no llega al 70% que exige el relajado.
      final candidates = <Map<String, dynamic>>[
        {
          'videoId': 'halfTitle01',
          'title': 'Antes De Que',
          'author': 'Otro Canal',
          'durationSec': 166,
        },
      ];

      expect(
        YtSearchMatcher.pickBest(
          candidates,
          artist: 'Sofia Giusti',
          title: 'Antes De Que Salga El Sol',
          durationSec: 166,
        ),
        isNotNull,
        reason: 'estricto: 50% de título + duración exacta corrobora',
      );
      expect(
        YtSearchMatcher.pickBest(
          candidates,
          artist: 'Sofia Giusti',
          title: 'Antes De Que Salga El Sol',
          durationSec: 166,
          relaxed: true,
        ),
        isNull,
        reason: 'relajado: sin corroboración se exige 70% de título',
      );
    });

    test('C13: relajado rechaza un homónimo de otro artista con duración muy distinta', () {
      // Caso real: se coló "Antes De Que Salga El Sol" de Nacha Pop (220s)
      // cuando lo pedido duraba ~166s. El título coincide al 100%, así que
      // solo la duración puede delatarlo — el relajado la ignoraba del todo.
      final best = YtSearchMatcher.pickBest(
        [
          {
            'videoId': 'nachaPop001',
            'title': 'Antes De Que Salga El Sol',
            'author': 'Nacha Pop',
            'durationSec': 220,
          },
        ],
        artist: 'Sofia Giusti',
        title: 'Antes De Que Salga El Sol',
        durationSec: 166,
        relaxed: true,
      );
      expect(best, isNull);
    });

    test('C13: relajado sigue aceptando si la duración se desconoce', () {
      // La guarda de duración solo aplica cuando AMBAS se conocen: la
      // búsqueda de YouTube a menudo no trae duración, y exigirla ahí
      // volvería a dejar sin reproducir los temas de nicho (C12).
      final best = YtSearchMatcher.pickBest(
        [
          {
            'videoId': 'sinDuracion',
            'title': 'Antes De Que Salga El Sol',
            'author': 'Canal Random',
            'durationSec': null,
          },
        ],
        artist: 'Sofia Giusti',
        title: 'Antes De Que Salga El Sol',
        durationSec: 166,
        relaxed: true,
      );
      expect(best, isNotNull);
    });

    test('C13: un desfase moderado (≤30s) sí se acepta en relajado', () {
      final best = YtSearchMatcher.pickBest(
        [
          {
            'videoId': 'desfase25s',
            'title': 'Antes De Que Salga El Sol',
            'author': 'Canal Random',
            'durationSec': 191, // 25s de diferencia: otra masterización, no otra canción
          },
        ],
        artist: 'Sofia Giusti',
        title: 'Antes De Que Salga El Sol',
        durationSec: 166,
        relaxed: true,
      );
      expect(best, isNotNull);
    });

    test('el pase relajado sigue prefiriendo al candidato con artista confirmado', () {
      final ranked = YtSearchMatcher.pickTopCandidates(
        [
          {
            'videoId': 'randomChan1',
            'title': 'Antes De Que Salga El Sol',
            'author': 'Canal Random',
            'durationSec': null,
          },
          {
            'videoId': 'realArtist1',
            'title': 'Antes De Que Salga El Sol',
            'author': 'Sofia Giusti',
            'durationSec': null,
          },
        ],
        artist: 'Sofia Giusti',
        title: 'Antes De Que Salga El Sol',
        durationSec: 166,
        relaxed: true,
      );

      expect(ranked.first.videoId, equals('realArtist1'));
      expect(ranked.first.artistConfirmed, isTrue);
    });
  });

  group('pickTopCandidates: múltiples candidatos rankeados', () {
    test('devuelve varios candidatos ordenados por score y acotados a topN', () {
      final candidates = [
        {
          // Score alto: duración exacta, término de calidad en título,
          // canal VEVO y artista confirmado.
          'videoId': 'topPickA',
          'title': 'Anthem (Official Audio)',
          'author': 'Test Band VEVO',
          'durationSec': 200,
        },
        {
          // Score medio: duración con diff=10, artista confirmado, sin
          // términos de calidad ni canal especial.
          'videoId': 'topPickB',
          'title': 'Anthem',
          'author': 'Test Band',
          'durationSec': 210,
        },
        {
          // Pasa el umbral solo por duración en rango (diff=5), sin
          // artista confirmado ni términos de calidad -> score más bajo.
          'videoId': 'topPickD',
          'title': 'Anthem',
          'author': 'Someone Else',
          'durationSec': 205,
        },
        {
          // No pasa el umbral: ni duración conocida en rango ni artista
          // confirmado -> debe quedar excluido del todo.
          'videoId': 'topPickC',
          'title': 'Anthem Lyrics',
          'author': 'Random Channel',
          'durationSec': null,
        },
      ];

      final top2 = YtSearchMatcher.pickTopCandidates(
        candidates,
        artist: 'Test Band',
        title: 'Anthem',
        durationSec: 200,
        topN: 2,
      );

      expect(top2.length, equals(2));
      expect(top2[0].videoId, equals('topPickA'));
      expect(top2[1].videoId, equals('topPickB'));
      expect(top2[0].score, greaterThan(top2[1].score));

      // Con topN más grande que el número de candidatos que superan el
      // umbral, la lista se acota al número real de aprobados (3), no se
      // rellena ni incluye al que no pasó el filtro (topPickC).
      final top5 = YtSearchMatcher.pickTopCandidates(
        candidates,
        artist: 'Test Band',
        title: 'Anthem',
        durationSec: 200,
        topN: 5,
      );

      expect(top5.length, equals(3));
      expect(top5.map((c) => c.videoId), isNot(contains('topPickC')));
    });
  });

  test('ronda 5: un cover "Originally Performed by" no le gana al master aunque su duración sea exacta', () {
    final candidates = [
      {'videoId': 'K8v_DaCcORQ', 'title': 'Midnight City', 'author': 'M83', 'durationSec': 244, 'source': 'ytmusic'},
      {
        'videoId': 'DXkA94j07Wg',
        'title': 'Midnight City (Originally Performed by M83)',
        'author': 'Top 40 Hits',
        'durationSec': 255,
        'source': 'ytmusic',
      },
    ];
    final top = YtSearchMatcher.pickTopCandidates(candidates, artist: 'M83', title: 'Midnight City', durationSec: 254);
    expect(top.map((c) => c.videoId), ['K8v_DaCcORQ']);
  });

  group('ronda 5: covers de otro autor en YouTube Music', () {
    final midnightCity = [
      {'videoId': 'K8v_DaCcORQ', 'title': 'Midnight City', 'author': 'M83', 'durationSec': 244, 'source': 'ytmusic'},
      {'videoId': 'uBww4fSpdVA', 'title': 'Midnight City (Official Midnight City Anthem) (feat. Mc Reign)',
        'author': 'Madnezz', 'durationSec': 251, 'source': 'ytmusic'},
      {'videoId': 'GyTS8HtlEh8', 'title': 'Midnight City (M83)', 'author': 'Charlie Parra del Riego',
        'durationSec': 215, 'source': 'ytmusic'},
      {'videoId': 'dX3k_QDnzHE', 'title': "M83 'Midnight City' Official video", 'author': 'M83', 'durationSec': 244},
    ];

    test('el título que nombra al artista no confirma un resultado de YouTube Music de otro autor', () {
      final top = YtSearchMatcher.pickTopCandidates(midnightCity, artist: 'M83', title: 'Midnight City', durationSec: 244);
      final cover = top.where((c) => c.videoId == 'GyTS8HtlEh8');
      expect(cover, isEmpty, reason: 'versión rock de otro autor y 29 s más corta: ni siquiera es candidata');
      expect(top.first.videoId, 'K8v_DaCcORQ');
    });

    test('sin el master, el video oficial del artista le gana a los masters de otros autores', () {
      final withoutMaster = midnightCity.where((c) => c['videoId'] != 'K8v_DaCcORQ').toList();
      final top = YtSearchMatcher.pickTopCandidates(withoutMaster, artist: 'M83', title: 'Midnight City', durationSec: 244);
      expect(top.first.videoId, 'dX3k_QDnzHE');
      expect(top.first.artistConfirmed, isTrue);
    });

    test('un resultado de YouTube Music sin autor se sigue evaluando como antes', () {
      final top = YtSearchMatcher.pickTopCandidates([
        {'videoId': 'AQ69W-1Jb0M', 'title': 'La Bachata', 'author': '', 'durationSec': 165, 'source': 'ytmusic'},
        {'videoId': 'sBLM_LzfCz4', 'title': 'La Bachata - Mix', 'author': 'Manuel Turizo', 'durationSec': 2000,
          'source': 'ytmusic'},
      ], artist: 'Manuel Turizo', title: 'La Bachata', durationSec: 162);
      expect(top.map((c) => c.videoId), ['AQ69W-1Jb0M'],
          reason: 'un video de 33 minutos del artista no es la canción de 2:42');
    });
    // Ronda 8 (H-R8-5): candidatos reales de YouTube Music y de videos
  // capturados el 2026-10-11 con el motor (test/fixtures/yt_versions).
  group('Ronda 8: versiones equivocadas con candidatos reales', () {
    final data = jsonDecode(File('test/fixtures/yt_versions/r8_candidates.json').readAsStringSync())
        as Map<String, dynamic>;
    List<Map<String, dynamic>> cands(String q, String key) =>
        (data[q][key] as List).cast<Map<String, dynamic>>();

    test('Skyfall: un karaoke con "Perfomed" mal escrito no pasa; gana el master', () {
      final top = YtSearchMatcher.pickTopCandidates(cands('Adele Skyfall', 'WEB_music'),
          artist: 'Adele', title: 'Skyfall', durationSec: 286);
      expect(top.map((c) => c.videoId), isNot(contains('ryDo6_kojS4')));
      expect(top.map((c) => c.videoId), isNot(contains('ZNidK4geGjc')),
          reason: 'en YouTube Music otro autor es otro intérprete');
      expect(top.first.videoId, '4XWZT0bXudc');
    });

    test('Skyfall: un resultado sin autor (sello de recopilaciones) no le gana al video oficial', () {
      final pool = [...cands('Adele Skyfall', 'WEB_music'), ...cands('Adele Skyfall', 'WEB_video')];
      final top = YtSearchMatcher.pickTopCandidates(pool, artist: 'Adele', title: 'Skyfall', durationSec: 286);
      expect(top.first.videoId, 'DeumyOzKqgI', reason: 'Adele - Skyfall (Official Lyric Video), AdeleVEVO');
      expect(top.first.artistConfirmed, isTrue);
    });

    test('23: si el master falla, no queda ningún candidato de otro artista', () {
      final pool = [...cands('Morat 23', 'WEB_music'), ...cands('Morat 23', 'WEB_video')];
      final top = YtSearchMatcher.pickTopCandidates(pool, artist: 'Morat', title: '23', durationSec: 187, topN: 20);
      expect(top.first.videoId, 'P2INIp4Ic1Q');
      expect(top.where((c) => !c.artistConfirmed).map((c) => c.title), isEmpty);
    });

    test('2002: sin covers de otros intérpretes entre los candidatos', () {
      final pool = [...cands('Anne-Marie 2002', 'WEB_music'), ...cands('Anne-Marie 2002', 'WEB_video')];
      final top = YtSearchMatcher.pickTopCandidates(pool,
          artist: 'Anne-Marie', title: '2002', durationSec: 187, topN: 20);
      expect(top.first.videoId, 'ee2mcqcGL_c');
      expect(top.where((c) => !c.artistConfirmed).map((c) => c.title), isEmpty);
    });

    test('con el motor de fábrica la duración llega leída del título: el master gana igual', () {
      List<Map<String, dynamic>> broken(String q, String id, int wrong) => [
            for (final c in cands(q, 'WEB_music'))
              c['videoId'] == id ? {...c, 'durationSec': wrong} : c,
          ];
      final morat = YtSearchMatcher.pickTopCandidates(broken('Morat 23', 'P2INIp4Ic1Q', 23),
          artist: 'Morat', title: '23', durationSec: 187);
      expect(morat.first.videoId, 'P2INIp4Ic1Q');
      expect(morat.map((c) => c.title), isNot(contains('SALMOS 23')));
      final anne = YtSearchMatcher.pickTopCandidates(broken('Anne-Marie 2002', 'ee2mcqcGL_c', 2002),
          artist: 'Anne-Marie', title: '2002', durationSec: 187);
      expect(anne.first.videoId, 'ee2mcqcGL_c');
    });

    test('Die Young: el master de "Ke\$ha" cuenta como de Kesha y le gana a los covers', () {
      final top = YtSearchMatcher.pickTopCandidates([
        {'videoId': 'Bgy3NB4c4ms', 'title': 'Die Young', 'author': 'Ke\$ha', 'durationSec': 212, 'source': 'ytmusic'},
        {'videoId': '5GcVGyqc8jg', 'title': 'Die Young', 'author': 'Betty .C.', 'durationSec': 214, 'source': 'ytmusic'},
        {'videoId': 'gOu3DHjPmgk', 'title': 'Die Young', 'author': '', 'durationSec': 213, 'source': 'ytmusic'},
        {'videoId': 'fAJ97djw6mY', 'title': 'Die Young', 'author': 'FTW Von', 'durationSec': 194, 'source': 'ytmusic'},
      ], artist: 'Kesha', title: 'Die Young', durationSec: 211);
      expect(top.first.videoId, 'Bgy3NB4c4ms');
      expect(top.first.artistConfirmed, isTrue);
      expect(top.map((c) => c.videoId), isNot(contains('5GcVGyqc8jg')));
    });

    test('un título de una palabra sigue aceptando un upload exacto sin artista', () {
      final top = YtSearchMatcher.pickTopCandidates([
        {'videoId': 'aaaaaaaaaaa', 'title': 'Borderline (Official Audio)', 'author': 'Some Uploads', 'durationSec': 238},
        {'videoId': 'bbbbbbbbbbb', 'title': 'Pedro Borderline', 'author': 'Other', 'durationSec': 237},
      ], artist: 'Tame Impala', title: 'Borderline', durationSec: 237);
      expect(top.map((c) => c.videoId), ['aaaaaaaaaaa']);
    });

    // Ronda 10: candidatos reales de YouTube Music (2026-10-21). Los dos
    // están a 3 s o menos y empataban; ganaba el primero, "Julia · LAGOS"
    // del álbum "Clásicos" (sin Lasso), en vez del sencillo con Lasso.
    test('Julia: dentro de la franja exacta gana la duración más cercana', () {
      final top = YtSearchMatcher.pickTopCandidates([
        {'videoId': 'YVGil3s2MWs', 'title': 'Julia', 'author': 'LAGOS', 'durationSec': 184, 'source': 'ytmusic'},
        {'videoId': 'P3Cmud4tq38', 'title': 'Julia', 'author': 'LAGOS', 'durationSec': 182, 'source': 'ytmusic'},
        {'videoId': 'jpUdtGShCt4', 'title': "Agus' Song (Mejor Dejarte Ir)", 'author': 'LAGOS', 'durationSec': 223, 'source': 'ytmusic'},
      ], artist: 'Lagos', title: 'Julia', durationSec: 181);
      expect(top.first.videoId, 'P3Cmud4tq38');
    });

    // Ronda 10: candidatos reales (2026-10-22). El master de Djo trae solo una
    // muestra sin audio; el siguiente, sin autor y "(By Djo)", es el karaoke
    // de ZZang KARAOKE. Debe descartarse para que gane el audio oficial de la
    // búsqueda de videos.
    test('End of Beginning: el karaoke "(By Djo)" sin autor no entra; gana el audio oficial', () {
      final top = YtSearchMatcher.pickTopCandidates([
        {'videoId': 'OjzP82N4DxY', 'title': 'End of Beginning (By Djo)', 'author': '', 'durationSec': 164, 'source': 'ytmusic'},
        {'videoId': 'xy3AcmW0lrQ', 'title': 'Djo - End Of Beginning (Official Audio)', 'author': 'Djo Music', 'durationSec': 160},
        {'videoId': 'B3Z4XGAxJB0', 'title': 'Djo - End Of Beginning (Lyrics)', 'author': 'Dan Music', 'durationSec': 160},
      ], artist: 'Djo', title: 'End of Beginning', durationSec: 159);
      expect(top.map((c) => c.videoId), isNot(contains('OjzP82N4DxY')));
      expect(top.first.videoId, 'xy3AcmW0lrQ');
    });

    test('en YouTube Music, sin autor no se confirma al artista aunque el título lo nombre', () {
      final top = YtSearchMatcher.pickTopCandidates([
        {'videoId': 'aaaaaaaaaaa', 'title': 'Song (Djo Cover)', 'author': '', 'durationSec': 160, 'source': 'ytmusic'},
        {'videoId': 'bbbbbbbbbbb', 'title': 'Song', 'author': '', 'durationSec': 160, 'source': 'ytmusic'},
      ], artist: 'Djo', title: 'Song', durationSec: 160);
      expect(top.every((c) => !c.artistConfirmed), isTrue);
    });
  });
});

  group('Ronda 14: versiones equivocadas con candidatos reales', () {
    final data = jsonDecode(File('test/fixtures/yt_versions/r14_candidates.json').readAsStringSync())
        as Map<String, dynamic>;
    List<Map<String, dynamic>> cands(String q, String key) =>
        (data[q][key] as List).cast<Map<String, dynamic>>();

    test('"???": un título de solo signos ya no acepta cualquier canción del artista', () {
      final music = YtSearchMatcher.pickTopCandidates(cands('Danny Ocean ???', 'WEB_music'),
          artist: 'Danny Ocean', title: '???', durationSec: 203, topN: 20);
      expect(music, isEmpty, reason: 'YouTube Music no la trae: antes ganaba "Me Rehúso"');

      final pool = [...cands('Danny Ocean ???', 'WEB_music'), ...cands('Danny Ocean ???', 'WEB_video')];
      final top = YtSearchMatcher.pickTopCandidates(pool, artist: 'Danny Ocean', title: '???', durationSec: 203, topN: 20);
      expect(top.first.videoId, '-qcrwsIJ9Yw', reason: 'Danny Ocean - ??? (Visualizer), canal oficial');
      expect(top.every((c) => c.title.contains('???')), isTrue);
    });

    test('un título con letras sigue comparándose por palabras (sin cambios)', () {
      final top = YtSearchMatcher.pickTopCandidates(cands('Danny Ocean ???', 'WEB_video'),
          artist: 'Danny Ocean', title: 'Me Rehúso', durationSec: 206);
      expect(top.first.title, contains('Me Rehúso'));
    });

    test('Hotline Bling: el instrumental del canal oficial queda fuera y gana el master', () {
      final top = YtSearchMatcher.pickTopCandidates(cands('Drake Hotline Bling', 'WEB_video_2026_12_01'),
          artist: 'Drake', title: 'Hotline Bling', durationSec: 267, topN: 20);
      expect(top.map((c) => c.videoId), isNot(contains('yR2R0N-YWmE')));
      // Verificado contra la preview de Deezer: residuo < 1 % (es el master).
      expect(top.first.videoId, 'zt6aRKpf9T4');
    });
  });
}
