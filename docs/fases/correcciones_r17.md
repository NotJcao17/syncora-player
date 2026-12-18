# Decimoséptima ronda de correcciones (2026-12-17)

## Windows: "se queda cargando infinitamente"

**Registro (PC, 22:38):** la extracción con VISIONOS salió bien, `open()` volvió en 49 ms y luego
mpv avisó `[ffmpeg] https: HTTP error 403 Forbidden` (antes, `Reading plaintext playlist`: mpv leyó
la respuesta de error como si fuera una lista). Después, nada: la app quedó cargando para siempre.

**Dos cosas:**
1. **El 403 es de YouTube y pasajero.** La misma URL, minutos después, abría bien desde Node, curl y
   ffmpeg (con y sin rango, desde el segundo 128 y con las cabeceras de ffmpeg). Esa misma noche
   YouTube contestó "not a bot" a extracciones desde esa IP. Una URL que YouTube rechaza al
   reproducirla es parte de lo mismo: no se puede evitar, hay que recuperarse.
2. **En Windows nadie escuchaba el error.** El controlador reintenta con una URL nueva solo si
   `setUrl` lanza (`_loadStreamWithFreshRetry`). En Android `setAudioSource` espera a que ExoPlayer
   abra y lanza ante un 403; en Windows `Player.open()` de media_kit vuelve enseguida y el 403
   llega después. `MediaKitEngine` solo marcaba error ante un EOF sin sonar, y mpv no terminó:
   quedó esperando.

**Arreglo (`MediaKitEngine`):**
- `setUrl` espera a que mpv abra el archivo (duración conocida) o falle (`HTTP error 4xx/5xx` en su
  registro, `stream.error`, EOF sin sonar) y lanza `MediaKitOpenException`; tope de 20 s
  (`openTimeout`). Con eso el controlador ya reintenta con una URL nueva y, si falla otra vez,
  sigue su camino de siempre (saltar, o pausar ante "not a bot").
- Si el error HTTP llega con la pista ya abierta (p. ej. al adelantar), se emite
  `AudioProcessingState.error` para que el controlador decida, en vez de quedarse esperando.
- Una carga anterior que seguía esperando se libera al empezar otra, al `stop()` y con un archivo
  local.

**Verificado con mpv real** (`tool/mediakit_open_check.dart`, con Syncora cerrada por el mutex de
una sola instancia): URL buena abre y suena; desde el segundo 128, también; con la firma alterada
(403) `setUrl` lanza en 44 ms; y la siguiente URL buena vuelve a abrir. Tests de las líneas de mpv
en `test/features/player/audio_engine/media_kit_engine_test.dart`.

Instalado en la PC con el instalador de la 1.4.3 recompilado (mismo número de versión; sin
publicar).

## Publicación y lo que se vio después (2026-12-18)

- App **1.4.4** (`v1.4.4`, build 11) publicada; instalada en la PC. El teléfono no estaba conectado.
- Recién instalada, la PC volvió a recibir 403 en todas las canciones (00:13-00:14). El arreglo
  hizo lo que debía: reintento con URL nueva, un salto y se detuvo, sin quedarse cargando. Entre
  23:09 y 00:03, con el mismo código, había reproducido seis canciones sin problema, y a las
  ~00:20 `tool/extraction_play_check.dart` (extracción con el isolate real de la app + mpv) abrió
  bien. **El 403 va y viene del lado de YouTube**; no es del código (la ronda 18
  apunta a la sesión y descarta la IP: `correcciones_r18.md`). Probable agravante:
  las pruebas de esa noche crearon muchas sesiones nuevas desde la misma IP (las sesiones nuevas
  son las que YouTube marca; ronda 15). Al probar, reutilizar una sesión en vez de crear una por
  corrida.
