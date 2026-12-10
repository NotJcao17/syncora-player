# Decimoquinta ronda de correcciones (2026-12-04)

Después de la 1.4.1. Cuatro puntos del usuario: la carga infinita al volver a abrir la app (móvil y
PC), doble toque en la lupa, y explorar "álbumes más escuchados".

## Carga infinita al volver a abrir la app

**Síntoma (usuario):** desde hace uno o dos días, al abrir la app después de un rato (sin música
sonando), ninguna canción arranca. En el móvil todas se quedan cargando y tras tres intentos se
saltan; reiniciar la app lo arregla. En PC se quedaba cargando sin fin, la ventana no se cerraba y
"siguiente" + "anterior" lo destrabó (o cerrar el proceso desde el Administrador de tareas). Nunca
pasa al pasar de una canción a otra mientras suena música.

**Lo que se pudo revisar sin registros:**
- En release no quedaba ningún rastro: el controlador escribe con `dev.log` (solo DevTools) y en
  Windows no hay consola. Windows tampoco registró un cuelgue (matar el proceso no deja evento).
- `ExtractionIsolate.request` no tiene techo de espera propio: si el isolate no contesta, la
  extracción de streaming (`_streamingBusy`) queda ocupada y las siguientes esperan detrás. Dentro
  del isolate cada llamada al motor sí tiene techo (25 s extraer, 20 s buscar), pero una extracción
  encadena varias (búsquedas, tres clientes, un reintento), así que con la red mal puede tardar
  minutos.
- El motor guarda las instancias de Innertube (la "sesión" de YouTube) mientras viva el proceso y
  solo las renueva ante "not a bot". Reiniciar la app crea una sesión nueva: es lo único que el
  usuario hizo que siempre arregla el móvil.
- En Windows, `mpv` usa su espera de red por defecto (`network-timeout` no se configura). Si un
  stream deja de llegar, se queda en `buffering` hasta que vence; "siguiente" abre otro stream, y
  cerrar la ventana destruye el reproductor, que espera a su hilo de red. Encajaría con el síntoma
  de PC; sin confirmar.

**Experimento (2026-12-04, descarta la sesión vieja):** se cargó el motor real en Node, se dejó
una sesión abierta y cada 20 min durante 5 h (16 rondas) se extrajo con esa sesión y con una nueva,
probando la URL. La sesión vieja **nunca falló**: ANDROID y ANDROID_VR extrajeron siempre y la URL
respondió 206; WEB falla en las dos por igual ("The page needs to be reloaded"), como ya se sabía.
Las que fallaron fueron sesiones **nuevas** (rondas 9 y 14: "not a bot" en los tres clientes), así
que renovar la sesión al volver a la app no arreglaría nada y podría empeorarlo. Lo que el
experimento no reproduce: un proceso suspendido por el sistema, ni un cambio de red (Wi-Fi ↔ datos)
mientras la app estaba en segundo plano. La red del puente sí tiene techo (Dio, 15 s de conexión y
de lectura), así que una petición colgada para siempre tampoco encaja. Queda esperar el registro de
diagnóstico de la próxima vez que pase.

**Causa (2026-12-09, con el fallo activo en el teléfono; registro + logcat + pruebas en Node):**
cambio externo de YouTube, no de la 1.4.1.
1. **ANDROID ya no da URLs**: `/player` contesta `OK` pero solo con SABR (`serverAbrStreamingUrl`,
   formatos sin `url`), también con su versión actual (21.26.364). El motor lo reporta como
   "Streaming data not available" **sin motivo**. Al principio salía en unas sesiones y en otras no
   (reiniciar la app a veces lo arreglaba); el 2026-12-09 ya salía en todas.
2. **ANDROID_VR "extrae", pero sus URLs solo sirven el primer MB**: `bytes=0-1048575` da 206;
   sin `Range`, con `bytes=0-` o con cualquier trozo pasado el primer MB, 403. ExoPlayer fallaba
   con `Response code: 403`, se pedía otra URL igual de inútil y la canción se saltaba. yt-dlp lo
   documenta: desde 2026-08-17 todos los formatos de ANDROID_VR 1.65.10 dan 403 sin PoToken.
3. Ningún otro cliente de youtubei.js 18.x sirve (IOS 404; TV, TV_SIMPLY, WEB_EMBEDDED,
   YTMUSIC_ANDROID 400; MWEB y WEB "The page needs to be reloaded").

**Arreglo:**
- **Cliente VISIONOS** (el que yt-dlp usa por defecto desde 2026.10) en `engine/src/glue.js`:
  youtubei.js no lo conoce, así que se llama a `/player` a mano con el `visitorData` de una sesión
  WEB (sin él, YouTube pide "not a bot"). Da URLs directas y completas de audio mp4 sin PoToken;
  se elige 140 o 139 según la calidad. Clientes del motor: `VISIONOS, ANDROID, WEB` (ANDROID_VR
  fuera). Motor 202612100110 (youtubei.js 18.3.0). No sirve para videos "para niños" (cae a
  ANDROID).
- **`Range: bytes=0-` en Android** (`JustAudioEngine.withYoutubeRange`): sin `Range`, YouTube
  frena la descarga a ~32 KB/s; con ella, el archivo entero llega en menos de 0,2 s. ExoPlayer no
  la manda al empezar desde 0 y pone la suya al adelantar (la de por defecto queda debajo). En
  Windows no: mpv siempre la manda y, si ya hay una fija, no pone la suya (rompería adelantar).
- `StreamUrlProbe` (`lib/core/extraction/stream_url_probe.dart`): antes de entregar una URL, el
  isolate pide 2 bytes. Ojo: **no** detecta el límite de 1 MB de ANDROID_VR (los trozos chicos
  pasan); sirve para URLs que YouTube rechaza de entrada. 401/403/404/410 = rechazada y se prueba
  el siguiente cliente; sin red o 5xx no se descarta.
- `ExtractionIsolate.looksLikeSessionRefusal`: si ningún cliente dio audio y alguno contestó sin
  motivo o dio una URL rechazada, se renueva la sesión y se reintenta una vez, con el enfriamiento
  de 1 min del "not a bot". Renovar de más no conviene: varias sesiones nuevas seguidas desde la
  misma IP terminaron en "not a bot".
- Tests: `test/core/extraction/stream_url_probe_test.dart`, `withYoutubeRange` en
  `just_audio_engine_test.dart`.
- Si VISIONOS también cae: yt-dlp con runtime de JS usa `tv_samsung` (necesita el reproductor JS
  para descifrar), y con cuenta `tv_downgraded`/`web`. Revisar `_DEFAULT_CLIENTS` en
  `yt_dlp/extractor/youtube/_video.py` antes de probar a ciegas.

**Registro de diagnóstico (nuevo):** `lib/core/diagnostics/diagnostic_log.dart` guarda en un
archivo lo que hacen el reproductor y el motor (sin peticiones de red sueltas ni URLs de audio) y
cuándo la app pasa a segundo plano y vuelve. Tope de 768 KB (conserva la mitad reciente).
- Windows: `%LOCALAPPDATA%\com.syncora\Syncora Player\logs\syncora_diag.log`.
- Android: `adb pull /sdcard/Android/data/com.syncora.syncora_player/files/logs/syncora_diag.log`.
La próxima vez que pase, ese archivo dice en qué paso se queda.

## Doble toque en "Buscar" (móvil)

Dos toques seguidos (450 ms) en "Buscar" de la barra inferior abren el buscador con el teclado.
El primer toque navega en el acto, sin esperar a ver si viene otro (`MobileNavTapTracker` en
`tab_scroll_to_top.dart`). La pantalla de búsqueda escucha `searchFocusRequestProvider`; si el
segundo toque llega antes de que termine de montarse, lo atiende al aparecer. Solo en la barra del
móvil (en PC el buscador ya está a la vista). Tests en `tab_scroll_to_top_test.dart`.

## Álbumes más escuchados (explorado, sin implementar)

**Casi todo ya existe:**
- Cada escucha guarda `album_id` (en la base local del PC: 1891 de 1891 filas).
- `get_listening_stats` (RPC, migración 12) ya devuelve `top_albums` (ms y reproducciones) y
  `distinct_albums`; `user_stats_monthly` ya guarda `top_albums` (20 por mes, migración 22).
- La app ya los lee: `StatsSnapshot.topAlbums` y `distinctAlbums`, también en modo local
  (`StatsCalculator`). **No hace falta ninguna migración ni cambio en Supabase.**

**Lo que falta (todo en la app):**
- `albumMetaProvider` (título, artista y portada por id), igual que `artistMetaProvider`: Deezer
  `/album/{id}` con la caché `StatsMetadataCache` (un tipo nuevo `album`, misma tabla, sin cambiar
  el esquema). Una petición por álbum nuevo, y luego caché sin caducidad.
- Una sección "Álbumes" en Estadísticas como las de artistas y canciones, y opcionalmente una
  cifra "Álbumes" o una tarjeta en el Wrapped.
- Tests del provider y de la sección.

**Costo:** chico, media ronda. Sin costo de servidor (el RPC ya los calcula).

**Decisión pendiente:** qué hacer con los sencillos. Deezer da `record_type` (`album`, `single`,
`ep`, `compile`). En el top 15 del usuario solo uno es sencillo ("UGH / OTROS LUGARES"), así que
mostrarlos tal cual se ve bien; filtrarlos costaría una petición por álbum que ya se hace igual.
Las recopilaciones sí conviene revisarlas: `CanonicalVersionResolver` ya cambia la versión de una
recopilación por la del álbum original al reproducir, pero escuchas viejas pueden apuntar a una.

## Publicación (2026-12-09)

- App **1.4.2** (`v1.4.2`, build 9) con APK e instalador; probada en el teléfono y en Windows
  (reproducir y adelantar). `FALLBACK_VERSION` de la web en 1.4.2.
- Motor **202612100140** en `engine-channel` con rollout `next_launch` ("aplicar a todos"): sin él
  no le llegaba a nadie, porque con el motor viejo la extracción "salía bien" (ANDROID_VR daba URL)
  y el que fallaba era el reproductor, así que la app nunca daba el motor por roto. Las versiones
  viejas de la app en Android lo usan sin la cabecera `Range` (descarga frenada a ~32 KB/s, el
  doble de lo que pide el audio de 128 kbps; sin probar en un teléfono): conviene actualizar a la 1.4.2.
- Ojo al publicar el motor a mano justo después de un push: el número de build es la fecha al
  minuto y `sign.mjs` rechaza uno igual; la primera corrida con "aplicar a todos" falló por eso y
  hubo que repetirla.
