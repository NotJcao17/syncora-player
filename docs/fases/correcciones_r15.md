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

**Experimento en curso:** `stale_session.mjs` (en el scratchpad de la sesión) carga el motor real
en Node, deja una sesión abierta y cada 20 min durante ~5 h extrae con la sesión vieja y con una
nueva, y prueba la URL. Si la vieja empieza a fallar, la causa es la sesión.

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
