# Decimocuarta ronda de correcciones (2026-12-01)

Después de la 1.4.0. Seis puntos del usuario: cuatro arreglos, una investigación con arreglo (Android
Auto en un coche real), una evaluación que quedó para después (modo sin conexión) y dos versiones
equivocadas del matcher.

## Arreglos

1. **Quitar la canción de una playlist desde "Agregar a playlist"** (el "+" del reproductor a
   pantalla completa y el menú de una canción: es el mismo selector, `multi_playlist_picker.dart`).
   Las playlists que ya tienen la canción salen **marcadas** (antes grises y bloqueadas);
   desmarcarlas la quita al confirmar ("Se quitará de esta playlist"). El botón dice "Agregar",
   "Quitar" o "Guardar cambios" según lo elegido. El selector devuelve `PlaylistPickerResult`
   (`add`/`remove`).
   - `removeTrackFromPlaylistSynced` (`add_to_playlist_service.dart`): nube primero y luego local
     (Pitfall #28). Quita **todas** las filas que son la canción con el mismo criterio del selector
     (mismo id, o mismo título y artista: `PlaylistDao.songEntriesInPlaylist`). La nube borra por
     `track_id` (Pitfall #30), y aquí se quieren quitar todas las copias, así que nube y local
     coinciden. Sin red no toca la copia local y avisa "No se pudo quitar de X".
   - Una playlist sin `remoteId` (modo sin cuenta) solo se toca en local.
   - Tests: `add_to_playlist_service_test.dart` (quitar, sin red, solo local, agregar y quitar a la
     vez, y el selector).
2. **Sonaba un instante la canción en pausa al darle play a una playlist.** El botón de play de la
   cabecera (playlist, álbum, colecciones de catálogo, artista) llamaba `setQueue(...)` sin esperar y
   luego `controller.play()`. `setQueue` ya reproduce; mientras consultaba si la pista nueva estaba
   descargada (primer `await`), ese `play()` reanudaba el motor, que todavía tenía cargada la pista
   vieja en pausa, hasta el `stop()` de la carga nueva. Dos arreglos: `play()` no hace nada mientras
   se prepara otra pista (`_preparingPlaybackGeneration`, esa carga ya termina en play) y se quitó
   el `play()` sobrante de las cuatro pantallas. Test en `syncora_player_controller_test.dart`
   ("Play mientras se prepara otra pista"); el `FakeAudioEngine` ahora registra qué fuente tenía
   cargada en cada `play()` (`playedSources`).
3. **Tocar "Inicio" o "Biblioteca" estando ya ahí sube la pantalla** (como Spotify).
   `tab_scroll_to_top.dart`: el shell avisa con `tabRetapProvider` solo si la ruta es exactamente la
   raíz de la pestaña; desde una subpantalla (una playlist abierta) el toque sigue volviendo a la
   raíz. Inicio pasa el controlador a su `CustomScrollView`; en Biblioteca va como
   `PrimaryScrollController` alrededor de la lista, porque cada filtro arma su propia lista sin
   controlador (en móvil la toman sola; en PC Biblioteca es la barra lateral y no aplica). Test:
   `tab_scroll_to_top_test.dart`.

4. **Wrapped: un título de una sola palabra larga se partía letra a letra** ("Cienciaficció / n"
   en la tarjeta de canciones). `wordFitScale` (`wrapped_screen.dart`) achica la letra de los
   títulos de las tarjetas de artistas y canciones hasta que la palabra más larga quepa (mínimo
   70 %); el nombre nunca se cambia. Test en `wrapped_card_test.dart` ("palabras largas").
   `tool/promo_wrapped.dart` genera las tarjetas de publicidad con la misma `WrappedCard`.

## Android Auto en un coche real

**Síntoma:** con "Fuentes desconocidas" activado, en el coche no aparecía nuestra pantalla. En el
DHU sí había funcionado.

**"Iniciar servidor de unidad principal" no tiene nada que ver:** solo sirve para conectar el DHU de
la PC. En un coche no hace falta.

**"Fuentes desconocidas" sí sirve para nosotros:** deja pasar apps de medios (las de plantillas de
Car App Library y las de proyección no). Somos una app de medios (`automotive_app_desc` con
`media`, `MediaBrowserService` exportado).

**Causa encontrada (medida en el teléfono):** en el DHU la app estaba abierta; en un coche suele
estar **cerrada**. Android Auto despierta el servicio de audio y pide la raíz de navegación
enseguida. Forzando ese arranque (`am force-stop` y `am start-foreground-service` del
`AudioService`), Dart tarda **~1.3 s** en registrar el handler (`Servicio de audio listo`). Durante
esa ventana `audio_service` (`AudioService.onLoadChildren` con `listener == null`) contesta **una
lista vacía**: Android Auto se queda con una raíz sin pestañas y no vuelve a preguntar.

**Arreglo:** al quedar listo el handler, `_refreshAndroidAutoRoots` (`player_providers.dart`) avisa
`notifyChildrenChanged` de la raíz y de "recientes", y Android Auto vuelve a pedirlas, ya con datos.
Va por `AudioServicePlatform` (dependencia directa `audio_service_platform_interface`, la misma
0.1.3 que ya venía) porque `AudioService.notifyChildrenChanged` manda `options` nulo y
`MediaBrowserServiceCompat` lo rechaza.

**Si sigue sin verse en el coche de alguien**, en este orden:
1. Una versión posterior a la 1.4.0 (la que trae este arreglo).
2. Android Auto → Ajustes → **Personalizar launcher**: que Syncora esté marcada (las apps nuevas
   pueden quedar ocultas).
3. Tras activar Fuentes desconocidas: desconectar el teléfono del coche, forzar cierre de Android
   Auto y volver a conectar.

## Modo sin conexión (evaluado, para después)

Pedido: un ajuste que haga que la app se comporte como sin internet, con un banner, sin apagar los
datos. **No se implementó: tiene más superficie de la que parece.**

- Lo fácil: casi toda la app decide "sin conexión" con `isConnectedProvider`
  (`connectivity_service.dart`, 20 archivos lo usan, incluido el reproductor, que con eso ya solo
  toca descargas). Forzarlo a `false` con un ajuste del dispositivo y cambiar el texto del banner
  es poco código.
- Lo que no pasa por ese provider y seguiría usando datos: la cola de descargas
  (`download_service.dart` usa `Connectivity()` directo), el sync del arranque y de Biblioteca, la
  búsqueda de actualizaciones de la app y del motor (`engine_manager.dart`), las portadas que no
  están en caché (`CachedNetworkImage`) y las de Android Auto (`CoverArtProvider`, en Kotlin).
  Cada uno es un cambio chico, pero son seis lugares con su propio test.
- Riesgo: la capa de conectividad ya rompió el arranque de Android una vez (comentario en
  `isConnectedProvider`).
- Si se hace: ajuste en `AppSettingsStore`, `isConnectedProvider` que lo lee primero, banner
  "Modo sin conexión · Desactivar", y cortar en esos seis caminos. Una ronda chica-mediana.

## Versiones equivocadas

Diagnóstico corriendo la misma escalera de búsquedas que la app con el motor en Node
(`engine/test/harness.mjs`) y el `YtSearchMatcher` real sobre esos candidatos. Fixture:
`test/fixtures/yt_versions/r14_candidates.json`.

- **"???" de Danny Ocean sonaba "Me Rehúso".** `norm("???")` queda vacío y `_titleOverlap` con el
  título esperado vacío devolvía 100 % para **cualquier** candidato. YouTube Music no tiene "???"
  (devuelve otras de Danny Ocean) y "Me Rehúso", master del mismo artista, ganaba. **Arreglo
  general:** si el título esperado no tiene letras ni números, el candidato tiene que contener ese
  texto literal. Solo afecta a títulos hechos solo de signos. Ahora gana `-qcrwsIJ9Yw` ("Danny
  Ocean - ??? (Visualizer)", canal oficial, 205 s contra 203 s de Deezer).
- **"Hotline Bling" sonaba sin voz.** YouTube Music no trae el master de Drake (en la región de la
  prueba solo devuelve covers y karaokes, que se descartan). En la búsqueda de videos gana
  `yR2R0N-YWmE`: canal "Drake", "Drake - Hotline Bling (Explicit)", 267 s exactos, descripción
  "Music video by Drake performing Hotline Bling. (C) 2015 Cash Money Records". **Es el
  instrumental**: alineado contra el master queda en el mismo segundo, pero le falta ~90 % de la
  energía de la banda de voz. Medido así: se baja el audio de cada candidato y la preview de Deezer
  (30 s del master), se pasan a mono 8 kHz con ffmpeg, se alinean por correlación y se restan. Con
  el master el residuo es < 1 % (`zt6aRKpf9T4`: 0.6 %, el video oficial `uxpDa-c-4Mc`: 0.9 %); con
  `yR2R0N-YWmE`, 81 %.
  Ninguna señal de la búsqueda lo distingue (canal del artista, duración exacta, sin palabras de
  instrumental), así que una regla general castigaría subidas legítimas. **Arreglo puntual:**
  `YtSearchMatcher.knownWrongVideoIds`, lista de videos verificados como otra grabación que se
  descartan siempre. Ahora gana `zt6aRKpf9T4` (el master).
- Ojo: quien ya tenga **descargada** una de estas dos canciones tiene el audio equivocado guardado;
  hay que borrar la descarga y volver a bajarla.

### Corrección manual por el usuario (explorada, sin implementar)

Si aparecen más casos, la lista fija obliga a sacar versión. Alternativa: "Esta no es la canción"
en el menú de la pista, que muestre los 5 candidatos aceptados (o una búsqueda de YouTube) y guarde
la elección. Para que valga en todos los dispositivos haría falta una tabla en Supabase
(`track_video_overrides`: usuario, track_id de Deezer, video_id) con RLS por usuario, leída al
sincronizar y consultada por el isolate antes de buscar (como `_resolvedMatchCache`, pero
persistente). Solo vale la pena si los casos siguen apareciendo; con dos en toda la vida de la app,
la lista fija alcanza.

## Pruebas en dispositivo
- Android: el selector de playlists desde el "+" (quitar, agregar y quitar a la vez, sin red), play
  de una playlist con otra canción en pausa (no debe oírse la anterior), tocar Inicio y Biblioteca
  estando ahí, "???" y "Hotline Bling".
- ~~Android Auto en el DHU con la app cerrada~~ **Verificado el 2026-12-01** (APK de release): con
  la app cerrada, Android Auto arrancó el proceso por el servicio, el aviso salió sin error y se ven
  las pestañas Inicio (Escuchado recientemente, con portadas), Biblioteca y Descargas, y el botón de
  búsqueda. Ojo al probar: si el DHU se cierra de golpe, el servidor de unidad principal del teléfono
  se apaga y hay que volver a iniciarlo; y el DHU no recibe clics por `PostMessage` ni comandos si
  se le redirige la entrada (el teléfono corta con "io error").
- PC: selector de playlists, play de playlist con otra en pausa.
