# Instrucciones para agentes en este repositorio

Antes de trabajar en cualquier tarea, leer **`docs/Documento_Maestro.md`** completo — es la fuente
de verdad de arquitectura, stack, metodología de trabajo y reglas del proyecto. No es opcional. Es el documento inicial, así que pudo haber sufrido cambios, pero estarían documentados en los documentos de fase.

## Reglas de Git (estrictas — ver Documento_Maestro.md, sección 1)

- Los commits llevan **solo mensaje/subject, sin cuerpo ni descripción extendida**.
- **Nunca** agregar `Co-authored-by` ni ninguna otra atribución de autoría del agente/IA a los commits.
- Al finalizar y validar cada fase de trabajo, el agente hace `git push` al remoto — no hace falta
  pedir confirmación para ese push normal (ya autorizado por esta regla). Esto **no** cubre
  operaciones destructivas o de reescritura de historia (`push --force`, `reset --hard`, etc.), que
  siempre requieren confirmación explícita del usuario en el momento, como en cualquier repo.

## Compilar release (obligatorio leer antes de generar un APK/EXE)

- Siempre `flutter build apk --release --no-tree-shake-icons` (y `flutter build windows --release
  --no-tree-shake-icons`). Sin la bandera la compilación falla: los íconos Solar se construyen con
  `IconData` no constante (`app_icons.dart`).
- Un drawable de Android que solo se nombre desde Dart (íconos de la notificación) tiene que estar en
  `android/app/src/main/res/raw/keep.xml`; si no, el reductor de recursos lo borra en release y la
  notificación y el reproductor de la pantalla de bloqueo desaparecen **solo en release**. Detalle en
  el Pitfall #32 de `docs/investigacion_y_pitfalls.md`.
- **Probar en dispositivo:** en Android, solo `flutter run --release` o instalar el APK de release
  con `adb install -r`. **Nunca en debug**: se firma con otra llave que la app instalada y Flutter
  ofrece desinstalarla, lo que borra los datos y las descargas del usuario. Nunca desinstalar la app
  ni borrar datos sin preguntar. En Windows, `flutter run` comparte los datos con la app instalada
  (`%LOCALAPPDATA%\com.syncora`) y, si esa está abierta, le cede el control y se cierra: cerrarla
  antes.

## Dependencias parcheadas (obligatorio leer antes de actualizar paquetes)

- **`just_audio` no viene de pub.dev**: es una copia en `packages/just_audio/` (0.10.6) con una
  línea agregada en `AudioPlayer.java` para que ExoPlayer no decodifique la pista de video del itag
  18 de YouTube (batería; ronda 10). `pubspec.yaml` la usa con `dependency_overrides`, así que
  `flutter pub upgrade` **no** la actualiza ni avisa de versiones nuevas.
- Para actualizar just_audio, o si un cambio de `just_audio_platform_interface`/`audio_session`
  pide una versión más nueva: seguir `packages/just_audio/SYNCORA_PATCH.md` (copiar la versión
  nueva, volver a poner la línea y comprobar en el teléfono que no aparece `c2.*.avc.decoder` en
  logcat). Nunca quitar el override sin reponer el parche: volvería el gasto de batería sin que
  falle ningún test.

## Lanzar una versión nueva

Solo cuando el usuario pida **lanzar o publicar una versión** de la app: seguir
`docs/lanzar_version.md` (subir `version:` en `pubspec.yaml`, push, `installer/build_release.ps1`,
probar y `gh release create`). Los releases de la app nunca van como pre-release: la web descarga
siempre de `releases/latest`.

## Metodología de ejecución de la Fase 7 (orquestador + subagentes)

Mientras se ejecute `docs/plan_fase_7.md`, esta metodología aplica y **sobrevive a cualquier
`/compact` o sesión nueva** — si la memoria de la conversación se pierde, re-leer esta sección
y el plan basta para retomar sin perder nada importante:

- **Orden de fases:** estricto, el que define el plan (7.0 → 7.A → ... → 7.G). No reordenar ni
  paralelizar fases que dependen entre sí.
- **Un subagente por fase**, con contexto acotado a esa fase (no el plan completo).
- **Modelos:** Sonnet, effort medium.
- **Revisión independiente obligatoria** entre fases (subagente de `code-review` separado del que
  implementó), antes de dar la fase por cerrada.
- **Tests automatizados como gate de cada fase** — no pruebas manuales a medio camino; las
  manuales de `docs/matriz_de_pruebas.md` se agrupan al final de toda la Fase 7.
- **Marcar los checkboxes `[x]`** de `docs/plan_fase_7.md` a medida que se completan, y comitear
  seguido (no solo al cerrar la fase entera) — es la fuente de verdad de progreso, más confiable
  que la memoria de la conversación. Si aparece un hallazgo que cambia el plan, documentarlo ahí
  con el mismo formato de "hallazgo verificado" que ya usan H-1 a H-5, no aplicarlo en silencio.
- **Cuándo parar y preguntar al usuario:** decisión de diseño no cubierta por el plan, algo que
  una revisión de código no puede resolver con confianza, o cualquier acción destructiva/
  irreversible. Fuera de eso, seguir de fase en fase sin esperar aprobación en cada una.

### Eficiencia de tokens (agregado tras cerrar 7.F.1/7.F.2 — el ritmo de esas dos fases no es
sostenible, consumieron ~80% de una ventana de 5 horas)

Cada subagente arranca en frío y re-lee una porción del repo antes de hacer nada — ese costo fijo
se paga cada vez que se lanza uno. 7.F.1 y 7.F.2 lanzaron un agente implementador + un agente de
revisión independiente por sub-bloque (uno de ellos incluso se relanzó por un error de
`isolation: "worktree"` que no ve cambios sin commitear — un run entero desperdiciado), más
numerosas corridas de la suite completa de tests. Total: tres llamadas a subagente ya sumaron solo
ellas más de 550k tokens, sin contar el trabajo del orquestador. Para el resto de la Fase 7:

- **Revisión independiente solo para riesgo real, no por sub-bloque.** Reservar un subagente de
  revisión separado para
  cambios que toquen invariantes de riesgo real: cola manual/automática (D-1), auth, o lo que la
  Edge Function escribe/valida server-side. Para UI o lógica de bajo riesgo (ej. el modo "quitar"
  de 7.F.3, restringido por schema a IDs existentes — D-7 — así que estructuralmente no puede
  inventar nada; o 7.F.4 completa), el propio orquestador revisa el diff directamente leyendo los
  archivos, como se hizo con 7.E, en vez de lanzar otro agente.
- **Agrupar sub-bloques pequeños en una sola tanda de implementación**, en vez de un round-trip de
  agente por cada uno — 7.F.3 y 7.F.4 son buenos candidatos a implementarse juntos.
- **Un solo `flutter test` completo por fase, justo antes de comitear.** Durante la iteración/
  debugging, correr solo el archivo de test específico que se está arreglando
  (`flutter test test/ruta/al/archivo_test.dart`), nunca la suite entera repetidamente. Recordar
  también el bloqueo de Windows: nunca dos invocaciones de `flutter test`/`flutter analyze`/
  `flutter build` en paralelo (colisionan por un lock real sobre `sqlite3.dll` en
  `build\native_assets\windows\`) — esperar a que una termine antes de lanzar la siguiente, no
  reintentar en un loop.

### Estado actual (última actualización: 2026-12-18, ronda 18)

**Decimoctava ronda: publicada como 1.4.5 (2026-12-18), sin probar en el teléfono.** Detalle en `docs/fases/correcciones_r18.md`. Lo que no conviene
revertir: si YouTube rechaza (403) también la URL nueva, el controlador renueva la sesión de YouTube
(`resetEngine()`: instancias de Innertube **y cookies**) y hace un último intento, como mucho una vez
por minuto; crear sesiones seguidas hace que YouTube marque la IP.

### Estado actual (última actualización: 2026-12-17, ronda 17)

**Decimoséptima ronda: publicada como 1.4.4 (2026-12-18).** Detalle en
`docs/fases/correcciones_r17.md`. Lo que no conviene revertir: `MediaKitEngine.setUrl` espera a
que mpv abra o falle y lanza `MediaKitOpenException` (un 403 de YouTube llegaba después de
`open()` y la app quedaba cargando para siempre); el controlador solo reintenta con URL nueva si
`setUrl` lanza. Probar cambios del motor de Windows con `tool/mediakit_open_check.dart`.

### Estado actual (última actualización: 2026-12-17, ronda 16)

**Decimosexta ronda: publicada como 1.4.3 (2026-12-17), probada en el teléfono.** Detalle en
`docs/fases/correcciones_r16.md`. Lo que no conviene revertir: toda petición de audio de YouTube
fuera de mpv (descargador incluido) pasa por `withYoutubeRange` (`lib/core/extraction/youtube_range.dart`;
sin `Range` YouTube la frena a ~32 KB/s); y `EdgeToEdgeKeeper` vuelve a poner edge-to-edge en cada
`resumed`, porque el motor de Flutter de `audio_service` sobrevive a la ventana y una ventana nueva
viene sin él (franja negra abajo). Para reproducir ese fallo hace falta música sonando: en pausa,
"atrás" mata Dart y la app arranca de cero.

### Estado actual (última actualización: 2026-12-09, ronda 15)

**Decimoquinta ronda: publicada como 1.4.2 (2026-12-09) y motor 202612100140 por OTA con "aplicar
a todos".** Detalle en `docs/fases/correcciones_r15.md` — **leerlo antes de tocar los clientes del
motor (`engine/src/glue.js`, `engine.config.json`), `StreamUrlProbe` o las cabeceras de
`JustAudioEngine`**. YouTube dejó a ANDROID solo con SABR (sin URLs) y las URLs de ANDROID_VR
sirven solo el primer MB: el motor usa ahora **VISIONOS** (`/player` a mano con el `visitorData` de
una sesión WEB; youtubei.js no lo conoce). Lo que no conviene revertir: en Android las URLs de
YouTube llevan `Range: bytes=0-` por defecto (sin ella YouTube frena a ~32 KB/s), en Windows no
(rompería adelantar en mpv); y la prueba de URL de 2 bytes **no** detecta el límite de 1 MB.
Registro de diagnóstico en archivo (`lib/core/diagnostics/diagnostic_log.dart`): leerlo primero
ante cualquier fallo de reproducción que el usuario reporte.

### Estado actual (última actualización: 2026-12-01, ronda 14)

**Decimocuarta ronda: implementada; faltan las pruebas en dispositivo.** Detalle en
`docs/fases/correcciones_r14.md` — **leerlo antes de tocar "Agregar a playlist", el `play()` del
controlador, Android Auto o `YtSearchMatcher`**. Lo que no conviene revertir: desmarcar en el
selector quita la canción (nube primero, todas las copias); `play()` no hace nada mientras se
prepara otra pista y las cabeceras no llaman `play()` después de `setQueue` (sonaba la anterior);
al quedar listo `audio_service` se avisa `notifyChildrenChanged` a Android Auto, porque con la app
cerrada pide la raíz antes de que Dart esté listo y se quedaba con una lista vacía (Pitfall #40);
un título sin letras ni números ("???") se compara literal; y `knownWrongVideoIds` solo admite
videos verificados midiendo el audio contra la preview de Deezer. El modo sin conexión quedó
evaluado y sin implementar (plan en el documento).

### Estado actual (última actualización: 2026-11-22, actualizador)

**1.3.0 publicada. Actualizador de la app implementado para la 1.4.0** (avisa de versión nueva y la
descarga e instala desde `releases/latest` de GitHub). Detalle en `docs/fases/actualizador.md` —
**leerlo antes de tocar `lib/core/updates/`, `UpdateInstaller.kt`, el `[Run]` de
`installer/syncora.iss` o los nombres de los archivos del release**. Lo que no conviene revertir:
consulta al abrir como mucho cada 12 h y solo en release; la descarga se acepta solo con el
tamaño y el SHA-256 (`digest`) de GitHub; Android usa el instalador del sistema (`ACTION_VIEW` +
`UpdateFileProvider` privado, `REQUEST_INSTALL_PACKAGES`), no una sesión de `PackageInstaller`;
y en Windows la app vuelve a abrirse solo si el instalador recibe `/RELAUNCH=1`.

### Estado actual (última actualización: 2026-11-21, ronda 13)

**Decimotercera ronda: Android Auto tipo Spotify y widgets de Android; implementada, faltan las
pruebas en dispositivo.** Detalle en `docs/fases/correcciones_r13.md` — **leerlo antes de tocar el
árbol de Android Auto (`android_auto_browser.dart`), los widgets o `packages/syncora_android`**.
Lo que no conviene revertir: Android Auto solo dibuja portadas `content://` (las sirve
`CoverArtProvider`, público pero limitado a hosts de portadas y archivos de la app); las listas de
Android Auto se cortan en 400 filas (Binder); el widget "Reproduciendo" solo se repinta con cambios
de pista o play/pausa, nunca la posición; con la app cerrada sus botones abren la app; y lo nativo va
en el plugin local `syncora_android` porque la actividad de inicio es `AudioServiceActivity` y
cambiarla borraría el ícono de la pantalla de inicio de los usuarios.

### Estado actual (última actualización: 2026-11-21)

**Duodécima ronda de correcciones: probada en dispositivo (2026-11-21).** Detalle en
`docs/fases/correcciones_r12.md` — **leerlo antes de tocar el reproductor a pantalla completa, los
botones de aleatorio de las cabeceras, el buscador "Agregar canciones" de una playlist o widgets
de Android** (la investigación está ahí). Lo que no conviene revertir: el aleatorio de las cabeceras
(`ShuffleToggleButton`) solo cambia el modo, nunca reproduce; deslizar la portada usa el mismo
`SwipeToSkip` que el mini reproductor; y toda búsqueda "mientras escribes" pasa por `LatestSearch`
(espera + solo la última respuesta), porque las respuestas de Deezer llegan desordenadas.

### Estado actual (última actualización: 2026-11-20)

**Undécima ronda de correcciones: probada en dispositivo (2026-11-21).** Detalle en
`docs/fases/correcciones_r11.md` — **leerlo antes de tocar el mini reproductor móvil, "Agregar a
playlist", las previews de Descubrir, el título de la ventana de Windows o Android Auto**, y antes de
empezar un "Jam" (la investigación está ahí). Lo que no conviene revertir: las previews siguen el
volumen del reproductor principal; deslizar el mini reproductor exige distancia (un roce rápido no
basta) y "anterior" deslizando va siempre a la anterior; agregar a playlist pasa por
`add_to_playlist_service.dart` (nube primero) y las que ya tienen la canción no se pueden elegir;
en Android Auto solo se ve la navegación con "Fuentes desconocidas" activado (la app no viene de
Play Store).

### Estado actual (última actualización: 2026-10-21)

**Décima ronda de correcciones: probada en dispositivo y publicada como 1.2.0 (2026-10-22).**
Detalle en `docs/fases/correcciones_r10.md` — **leerlo antes de tocar los errores del motor de
audio, los saltos automáticos, `stop()` del controlador, lo que se publica al SO, la elección de
formato del motor o "Escuchado recientemente"**. Lo que no conviene revertir: `stop()` recuerda el
segundo (Android manda `stop` tras 10 min de pausa, Pitfall #37); en `JustAudioEngine`, `idle` con
`errorCode` es error (Pitfall #38); nunca dos saltos automáticos seguidos y el contador solo se
repone con reproducción real (≥3 s) o con una acción del usuario, nunca con una extracción exitosa;
al SO solo se publica lo que cambia (batería); YouTube solo da el itag 18 (video 360p) y una muestra
de menos de 32 kbps se rechaza para probar otro candidato (Pitfall #39). **just_audio es una copia
parcheada en `packages/just_audio/`** (no decodifica la pista de video): al actualizarlo, seguir
`packages/just_audio/SYNCORA_PATCH.md`.

### Estado actual (última actualización: 2026-10-15)

**Novena ronda de correcciones: publicada en la 1.2.0 (2026-10-22).** Detalle en `docs/fases/correcciones_r9.md` — **leerlo
antes de tocar `LRCLibApi` o el manejo de "not a bot" del motor**. Lo que no conviene revertir:
`LRCLibApi` nunca cachea un fallo temporal (429, timeout, sin red), solo una respuesta definitiva, y
reintenta los 429 respetando `Retry-After` (LRCLib los está dando a casi todo); y ante "not a bot" la
sesión de YouTube (instancias de Innertube + cookies) se renueva y se reintenta una vez, con
enfriamiento de 1 min (`YoutubeSessionRefresher`) para no renovar en bucle con la IP bloqueada.

### Estado actual (última actualización: 2026-10-11)

**Octava ronda de correcciones: probada en dispositivo y publicada como 1.1.0 (2026-10-11); migración 25 aplicada.** Detalle
en `docs/fases/correcciones_r8.md` — **leerlo antes de tocar el fin de pista del controlador, la
precarga, `YtSearchMatcher`, `ImportTrackMatcher`, el orden de playlists o el historial**. Lo que no
conviene revertir: un fin de pista se ignora mientras se carga otra (`just_audio` lo repetía en el
`stop()` y se saltaba una canción de cada dos; Pitfall #36); arrancar una pista limpia la pausa del
usuario; la precarga de la siguiente va por el carril de streaming y solo en los últimos 30 s; en
YouTube Music otro autor conocido se descarta y una duración igual a un número del título se toma
como desconocida; en la importación, más de 5 s de diferencia es otra grabación. El motor de fábrica
pasó a youtubei.js 18.1.0 (el 17.2.0 leía "23" como 23 s): no volver a uno viejo. Toda canción que
se sube a la nube lleva `order_index` (antes solo la importación: el resto quedaba en 0 y al volver a
bajar la playlist salía revuelto); la migración 25 repara el orden en la nube. El historial de
reproducción se arma una vez al entrar, con metadatos locales primero; `DeezerApi.getTrack` lanza
ante `{"error": ...}` en vez de devolver una pista "Desconocida". El borrado al cerrar sesión es una
sola transacción y volver a entrar espera a que termine (si no, la biblioteca quedaba vacía). Nada
visible en una lista debe animarse a 60 fps sin parar (el indicador de "sonando" lo hacía: 20-30 % de
GPU integrada); la posición se publica a la UI 4 veces por segundo.

### Estado actual (última actualización: 2026-10-09)

**Preparación del lanzamiento 1.0.** Detalle en `docs/fases/lanzamiento_v1.md` — **leerlo antes de
tocar compartir playlists, `followed_playlists`, los deep links `syncoraplayer://playlist`, el aviso
legal o la firma del APK**. Web en `https://syncoraplayer.app` (privacidad, términos, vista de
playlist compartida) y marca de Google verificada. Lo que no conviene revertir: compartir vuelve
pública la playlist (con confirmación); una playlist guardada de otro usuario (`isFollowed`) es de
solo lectura en todas partes y el sync de las propias la ignora; la migración 24 cierra un agujero
de RLS en `playlist_tracks` (cualquiera podía meter canciones en playlists ajenas); y el APK se firma
con `android/app/syncora-release.jks` + `android/key.properties` (fuera de git, con respaldo): sin
ellos el release falla en vez de firmarse con la llave de debug. La versión que muestra Configuración
sale del binario (`package_info_plus`): nunca escribirla a mano (la 1.0.1 salió diciendo v1.0.0).

### Estado actual (última actualización: 2026-10-08)

**Séptima ronda de correcciones: implementada y `ai-assistant` desplegada; faltan las pruebas en dispositivo.** Detalle en
`docs/fases/correcciones_r7.md` — **leerlo antes de tocar las versiones de Deezer
(`CanonicalVersionResolver`), "Crear cola con IA" o la búsqueda por letra**. Lo que no conviene
revertir: la búsqueda de Google de Gemini no existe en el plan gratuito (no volver a activarla);
lo ya sugerido va en `excludeTracks`, nunca en `contextTracks`; y la versión de una recopilación
solo se cambia si aparece el mismo ISRC en la discografía del artista; y la búsqueda por letra va
por YouTube Music (`MusicSearchRequest` del isolate), no por IA. Migración 23 (`account_exists`)
aplicada: detecta la cuenta eliminada desde otro dispositivo (`docs/fases/cambio_de_cuenta.md`).

### Estado actual (última actualización: 2026-10-05)

**Agregado mensual de estadísticas (H-S12): migración 22 verificada contra la base real y
aplicada el 2026-10-05 (cron diario intacto).** La poda de 90 días encogía los
meses ya agregados; ahora solo se escriben meses que siguen completos dentro de la retención.
Detalle en `docs/fases/rediseno_estadisticas.md`.

### Estado actual (última actualización: 2026-10-05)

**Datos de Windows fuera de Documentos:** todo va a `appDataDirectory()`
(`%LOCALAPPDATA%\com.syncora\Syncora Player`); nunca volver a usar
`getApplicationDocumentsDirectory()` para datos de la app. Detalle al final de
`docs/fases/cambio_de_cuenta.md`.

**Cambio de cuenta: los datos locales ya no pasan de una cuenta a otra.** Detalle en
`docs/fases/cambio_de_cuenta.md` — **leerlo antes de tocar cerrar sesión, iniciar sesión,
el modo sin cuenta o `account_data_owner.dart`**. Lo que no conviene revertir: el dueño de
los datos locales se conserva al cerrar sesión (limpia escrituras tardías si entra otra
cuenta); el borrado al entrar con otra cuenta va **antes** del sync; las descargas nunca se
borran; y Android no hace copia de seguridad ni transferencia de datos de la app
(`allowBackup="false"` + `data_extraction_rules.xml`), porque reinstalar restauraba la
cuenta vieja.

### Estado actual (última actualización: 2026-10-04)

**Sexta ronda de correcciones: cerrada, pruebas en dispositivo pasadas.** Detalle en
`docs/fases/correcciones_r6.md`. Lo que no conviene revertir: `KeyboardInsetFreeze` devuelve
**siempre** un `MediaQuery` (cambiar la estructura del árbol al abrir una ruta reconstruía el shell
entero y rompía el menú de perfil de PC); los menús contextuales del contenido van al navegador
raíz; la importación quita el BOM y reparte por `Playlist name` (TuneMyMusic), y el ISRC es solo
último recurso (o para comprobar la grabación cuando el álbum del archivo no aparece). Nunca
`GoRouterState.of` fuera del `builder` de una ruta: desde una hoja del shell se cuelga (Pitfall #34;
cómo diagnosticar un ANR en release, Pitfall #35).

### Estado actual (última actualización: 2026-10-03)

**Quinta ronda de correcciones: implementada y pusheada; migración 21 aplicada; faltan las
pruebas en dispositivo.** Detalle en `docs/fases/correcciones_r5.md` — **leerlo antes de tocar el
avance de pistas o el crossfade del controlador, la cola ("Mejorar cola" / "Crear con IA"),
portadas, letras, `SwipeActionTile`, la pantalla de playlist, límites o Android Auto**. Lo que no
conviene revertir: el crossfade es solo para el fin natural de una pista; "siguiente" no espera a
la carga (el guard cubre solo la mutación de la cola y las extracciones de streaming se reemplazan
entre sí); lo que se pide a la IA va a la cola manual y "Mejorar cola" (radio de Deezer, sin IA) es
la que intercala; las portadas de descargas no se borran por cantidad; conteos y portadas 2x2 de
playlists salen de `playlistSummariesProvider`, nunca de un `watchTracksOrdered` por tarjeta; y los
streams de Drift no se crean dentro de `build`. Hallazgo externo: Deezer `/artist/{id}/top` devolvía
vacío el 2026-10-03; "Populares" y "Esto es {artista}" se arman con la discografía.

### Estado actual (última actualización: 2026-10-02)

**Fase 8: implementada y pusheada.** OTA del motor de extracción, manejo de fallos del motor,
carpetas de playlists y feed "Descubrir". Detalle en `docs/fases/fase_8.md` — **leerlo antes de
tocar `lib/core/extraction/`, `engine/`, los workflows de `.github/`, carpetas o Descubrir**. Lo
que no conviene revertir: el motor completo (polyfills + youtubei.js + pegamento + clientes) vive
en `engine/` y se genera con `npm run build`, nunca como strings de Dart; **un motor que funciona
no se cambia solo** (lo descargado se activa solo si el activo falla, salvo "aplicar a todos"); el
activo persistido solo cambia con una extracción real exitosa; el de fábrica gana si es igual o más
nuevo; y la prueba en vivo desde GitHub sale "inconclusa" casi siempre (YouTube bloquea IPs de
datacenter). Sin pasos manuales pendientes: secreto `ENGINE_SIGNING_KEY` cargado, primer motor
publicado, migración 20 aplicada y `keepalive.yml` (workflows programados + Supabase) activo.
Falta solo la prueba en dispositivo.

### Estado actual (última actualización: 2026-10-01)

**Portadas propias de playlists y foto de perfil: cerrada, desplegada y probada (R2 + Worker +
`user-images`).** Detalle y guía de Cloudflare R2 en `docs/fases/portadas_y_fotos.md` — **leerlo
antes de tocar portadas, avatares o la función `user-images`**. Sin cuenta la imagen se queda en
`Documents/syncora/custom_images/`; con cuenta se sube a R2 solo por la Edge Function `user-images`
(las llaves nunca llegan a la app), que **no escribe en la BD**: el cliente guarda la URL con su JWT. Las lecturas pasan por el Worker `cloudflare/image-worker/` (r2.dev desactivado) para acotarlas al plan gratis.
Lo que no conviene revertir: nombre de objeto nuevo en cada subida (cachés), limpieza por
recolección de lo que ya no referencia ninguna fila del usuario con 10 min de gracia (no borrado
puntual), y el avatar sale siempre de `avatarInfoProvider`/`UserAvatar`.

### Estado actual (última actualización: 2026-09-25)

**Cuarta ronda de correcciones: cerrada, pruebas en dispositivo pasadas.** Pendientes que
quedaron (tirones en playlists grandes, teclado en "Mejorar cola con IA") al final de
`docs/fases/correcciones_r4.md`. Detalle en
`docs/fases/correcciones_r4.md` — **leerlo antes de tocar la importación, los gestos de deslizar,
fijar playlists o el manejo de errores del motor en el controlador**. Lo que no conviene revertir: la
importación vive en `ImportManager` (segundo plano, reanudable, cada bloque sube a la nube antes de
insertarse en local); deslizar a la derecha usa `SwipeActionTile` (solo desde el borde izquierdo,
nunca por velocidad) y no `Dismissible`; un error del motor en pausa **no** salta de pista; la
posición de sesión restaurada solo se aplica a su propia pista; y la importación resuelve con
`ImportTrackMatcher` (mismo artista obligatorio, álbum del CSV), porque la sintaxis avanzada
`artist:"X" track:"Y"` de Deezer ya no devuelve nada. Migración 18 y `ai-assistant` ya desplegadas.

### Estado actual (última actualización: 2026-09-24)

**Configuración: ajustes persistentes, almacenamiento real, temporizador de apagado y aviso legal.**
Detalle en `docs/fases/configuracion.md` — **leerlo antes de tocar Configuración, los ajustes o la
caché de portadas**. Todos los ajustes son **del dispositivo** (`AppSettingsStore`, sobre
`shared_preferences`, cargado antes de `runApp`); `profiles.download_wifi_only` queda sin uso a
propósito. La carpeta `syncora/covers` son las **portadas de las descargas**, no una caché: la caché
de imágenes real es la de `CachedNetworkImage`. El ecualizador se descartó (no es candidato de la Fase 8).

### Estado actual (última actualización: 2026-09-21)

**Rediseño de Estadísticas: implementado y verificado contra Supabase real; faltan las pruebas en
dispositivo.** Todo el detalle en `docs/fases/rediseno_estadisticas.md` — **leerlo antes de tocar
`lib/features/stats/`, `listening_history`, el registro de escuchas del controlador del reproductor
o el agregado mensual**. Once hallazgos documentados ahí como H-S1 a H-S11; los tres que no
conviene volver a descubrir: **el 68 % de las escuchas quedaban congeladas en los ~30 s del umbral**
porque la duración real solo se corregía en `dispose()`, que casi nunca corre (medido: 14 de 20
sesiones terminaban así); **el filtro anti-seek descartaba los ticks de posición tardíos**, que son
escucha real y llegan con cadencias distintas en Android y Windows; y **Deezer no devuelve género
en ningún endpoint de canción**, solo en `/album/{id}` (`genres.data[0].name`), por lo que se
resuelve por álbum con caché.

Decisiones cerradas que no conviene revertir: las estadísticas con cuenta se **agregan en Postgres**
(`get_listening_stats`, RPC) en vez de bajar filas — con 250 usuarios en plan free es la diferencia
entre >1 GB/mes de egress y ~30 MB/mes; **todo se guarda y suma en milisegundos** y se redondea solo
al pintar; y el historial crudo **sigue podándose a 90 días**, así que las ventanas de 6/12 meses y
"Todo" salen de `user_stats_monthly` con **totales exactos pero tops aproximados** (30 por mes), algo
que la UI advierte en vez de disimular.

El cron de agregación ya **no es un paso manual pendiente**: `pg_cron` estaba instalado y el job
quedó programado a diario (`aggregate-listening-stats-daily`). `stats_health()` (solo `service_role`)
dice de un vistazo si sigue vivo.

### Estado actual (última actualización: 2026-09-20)

**Rediseño de Inicio y Explorar: implementado, dos rondas de pruebas en dispositivo pasadas.** Todo el
detalle en `docs/fases/inicio_y_explorar.md` — **leerlo antes de tocar Inicio, Búsqueda o
cualquier cosa del catálogo de Deezer**. Ahí está la investigación completa de qué expone la API
pública de Deezer (verificada en vivo, incluidos los endpoints muertos: `/editorial/{id}/releases`
devuelve vacío siempre, `/radio/top` da error), y tres decisiones cerradas que no conviene
revertir por descuido: **las radios de Deezer no son deterministas** (dos llamadas seguidas
devuelven listas distintas), **Syncora no "sigue" playlists remotas — guardar es copiar**, y
**los mixes efímeros no se persisten nunca solos**: viven en memoria durante la sesión y solo
tocan la base de datos si el usuario pulsa Guardar. La excepción es **"On Repeat", que SÍ es una
playlist permanente** que la app mantiene y regenera sola cada semana, como "Tus me gusta".

También ahí: la causa de los **duplicados masivos de playlists** (`SyncService` no tenía guarda de
reentrancia y tres disparadores podían coincidir) y la trampa de Dart que colgó la primera versión
de esa guarda (`whenComplete` con cuerpo de flecha esperándose a sí mismo).

### Estado actual (última actualización: 2026-09-12)

**Tercera ronda de correcciones post-Fase 7: completa.** Plan, diagnóstico y estado en
`docs/fases/plan_correcciones_post_fase_7_r3.md` (leerlo antes de tocar reproductor, cola o
biblioteca). Cinco causas raíz confirmadas leyendo código, documentadas ahí como **H-R3-1 a
H-R3-5** — no volver a descubrirlas: no había manejo de foco de audio en Android; se publicaba
`idle` al SO entre pista y pista y eso soltaba el foreground service; `setQueue` en aleatorio
mezclaba solo la cola posterior al índice; la paleta del reproductor a pantalla completa solo se
calculaba en `initState`; y el historial insertaba una fila por cada arranque de la misma pista.

Dos decisiones de esa ronda que conviene no revertir por descuido: **la restauración de sesión es
continuidad exacta y no repuebla nada** (una "red de seguridad" que lo hacía resucitaba las pistas
que el usuario quitaba a mano — ver la justificación escrita en `syncora_player_controller.dart`),
y **la deduplicación de escuchas no aplica a una escucha ya completa**, para respetar la decisión
de la Fase 7.0 de que cada vuelta de repeat-one cuenta por separado.

Pendiente: las pruebas en dispositivo de esa ronda (Android y Windows) más los pasos manuales de
infraestructura que siguen abajo.

### Estado de la Fase 7 (última actualización: 2026-08-22)

**Fase 7 completa.** Cerradas, commiteadas y pusheadas a `master` (ver
`docs/fases/fase_7_{0,a,b,c,d,e,f,g,h,i}.md` para el detalle de cada una): **7.0, 7.A, 7.B, 7.C,
7.D, 7.E, 7.F.1, 7.F.2, 7.F.3, 7.F.4, 7.H, 7.I, 7.G**. Todas con `flutter analyze` limpio y la
suite de tests en verde en el momento de cerrarlas (343 tests al cerrar 7.G — 332 al cerrar 7.I;
+11 en 7.G).

7.G ("Estadísticas y Wrapped") fue la última fase del plan. Pantalla de Estadísticas con 4 vistas
(Semanal/Mensual sobre `listening_history` crudo; Anual/Desde-el-inicio sobre el nuevo agregado
`user_stats_monthly`, D-17), gateada por modo local según 7.I.6 (Anual y Desde-el-inicio ocultas,
no deshabilitadas, sin cuenta), tarjetas Wrapped tipo stories compartibles como imagen (D-20), y
entrada resumida desde Inicio (7.G.6). Toda la lógica de agregación vive en funciones puras
testeables (`StatsCalculator.fromRawEntries`/`rollupMonthlyRows`, mismo patrón que
`computeCanEdit`/`computeAuthRedirect` de 7.I), sin invariantes de riesgo real (no toca cola ni
auth), así que se revisó por el propio orquestador leyendo el diff directamente, sin subagente de
revisión separado — mismo criterio que 7.F.3/7.F.4. Sin hallazgos que corregir. Detalle completo en
`docs/fases/fase_7_g.md`, incluido el SQL exacto de `cron.schedule(...)` pendiente de correr
manualmente una vez habilitada la extensión `pg_cron` desde el Dashboard (mismo patrón de paso
manual que el hook de 7.H y la Edge Function de 7.E) — la función de agregación
(`aggregate_monthly_listening_stats()`, con `LEFT JOIN LATERAL` por usuario) nunca corrió contra
Postgres real, vale la pena revisarla antes de confiar en el cron en producción.

7.I (modo local / sin cuenta, D-23 a D-25) fue la fase de mayor superficie de la Fase 7 hasta
ahora — toca `auth`, routing, y gating de edición en ~6 pantallas. Revisión independiente en
**Opus** con effort alto (excepción pre-aprobada explícitamente por el plan solo para esta fase).
Encontró **3 hallazgos P0 de pérdida de datos real**, ya corregidos: la migración local → cuenta
no subía álbumes guardados, así que el primer `syncLibrary` tras crear la cuenta los podaba por
completo; `createPlaylist(isLiked: true)` a ciegas podía crear una segunda "Tus me gusta" al
iniciar sesión en una cuenta ya existente, con el dedup del sync borrando arbitrariamente una de
las dos (corregido con `getOrCreateLikedPlaylist`); y el modo local podía quedar "pegado" (con
sesión real pero flag de modo local todavía en `true`, sin salida) si la app crasheaba a mitad de
migrar (corregido con autocorrección en `main.dart` al siguiente arranque). Más 3 P1 (reentrancia
de la migración, duplicado de playlist en un reintento tras fallo parcial, 4 entradas de IA que
seguían visibles fuera de `library_screen.dart`) y 1 P2 cosmético, todos corregidos. Desviación
deliberada del plan: 7.I.5 (sync no-op) se cortó en los puntos de disparo de la UI en vez de en
`SyncService`, porque tocar ese servicio rompía los tests existentes que lo llaman directamente con
repos mockeados. Detalle completo en `docs/fases/fase_7_i.md`.

7.H (límite de 250 cuentas, D-22) tocó `auth` — categoría de riesgo real de la metodología — así
que sí se lanzó un subagente de revisión independiente (Sonnet), a diferencia de 7.F.3/7.F.4.
Encontró y ya se corrigió: un hueco real donde el rechazo del hook por cupo lleno (y cualquier
otro error de OAuth) desaparecía en silencio en Android/iOS porque el resultado de
`signInWithOAuth` ahí llega por un deep link fuera de `auth_screen.dart` (corregido con un bridge
nuevo, `auth_deep_link_errors.dart`); un fail-open en la función SQL del hook si la fila de
`app_config` llegara a faltar (corregido con fallback a 250); y una nota documentada (sin cambio de
código) sobre el acoplamiento del mensaje genérico de error de hooks si se agrega un segundo hook
en el futuro. El botón "usar sin cuenta" que el plan original pedía junto al mensaje de cupo lleno
se dejó deliberadamente fuera: 7.I (modo local) todavía no existe en el código en este punto, así
que no hay destino real al que apuntar — se cablea en 7.I.3. Detalle completo en
`docs/fases/fase_7_h.md`.

7.F.1 ("Crear playlist con IA") quedó con 3 bugs reales encontrados y corregidos por el
orquestador antes de la revisión (churn de suscripciones Drift por crear un `Stream` inline en
cada rebuild, un `Timer` interno de Drift que quedaba pendiente en tests sin
`closeStreamsSynchronously`, y `FlutterSecureStorage` real colgando un test por no mockear
`aiKeyStorageProvider`), más 4 hallazgos de la revisión independiente (Sonnet) ya corregidos: falta
de cobertura de test en el camino exitoso (agregada), doble-tap posible en "Crear con IA"
(agregado flag `_isSubmitting`), mensaje de validación que prometía más de lo que exigía (agregado
`_hasAnyParamSet`), y un carácter soft-hyphen suelto en `prompts.ts`.

7.F.2 ("Crear cola con IA") se implementó reusando piezas de 7.F.1 (widgets de progreso/vista
previa extraídos a `lib/core/widgets/ai_generation_steps.dart`, compartidos por ambas). Su
revisión independiente fue en **Opus** (no Sonnet) porque toca `syncora_player_controller.dart` —
mismo criterio de riesgo que justificó Opus para 7.A. Encontró y ya se corrigió: un borde real
donde `interleaveIntoAutoQueue` podía violar D-1 (promovía una pista de la cola manual a "sonando
ahora" tras restaurar una sesión con `currentTrack` null y `manualQueue` no vacía — cubierto con un
test dedicado, para lo que el controller ganó un `sessionStorage` inyectable solo para tests); el
paso de intercalado "cada 3" fijo del plan dejaba las sugerencias sobrantes en un bloque al final
en el caso de uso principal, corregido a paso adaptativo (**hallazgo H-8** en
`docs/plan_fase_7.md`); y 3 P2 menores (`ref.read` antes de chequear `mounted` en ambos archivos
7.F.1/7.F.2, `addPostFrameCallback` sin guarda de `mounted`, muestreo de contexto que podía
descartar la pista actual). Detalle completo de ambos sub-bloques en `docs/fases/fase_7_f.md`.

7.F.3 ("Modificar playlist con IA") y 7.F.4 ("Buscar canción por fragmento de letra") se
implementaron juntas en una sola tanda (metodología de eficiencia de tokens, ambas son chicas) y
revisadas por el propio orquestador leyendo el diff directamente, sin subagente de revisión
separado — ninguna toca invariantes de riesgo real (D-1/cola o auth). Antes de implementarlas se
extrajo el parseo `result['tracks']`/`result['songs']` y el recorte D-5 a la cantidad exacta
(duplicados casi línea por línea en 7.F.1/7.F.2) a dos métodos estáticos nuevos en
`playlist_import_export_service.dart` (`parseTrackSuggestions`, `trimToCount`), usados ahora por
las 4 hojas de IA — el resto del esqueleto (`setState`/`mounted`/manejo de pasos) se dejó sin
abstraer, es puro cableado de UI con más costo de abstracción que ahorro real. Sin bugs encontrados
en la revisión de este sub-bloque. Detalle completo en `docs/fases/fase_7_f.md`.

**La Fase 7 está completa — no queda ninguna fase pendiente de implementar en `docs/plan_fase_7.md`.**
Lo que sigue son pasos manuales de infraestructura (ver abajo) y las pruebas humanas de
`docs/matriz_de_pruebas.md`.

**Hallazgos verificados durante la Fase 7 que no estaban en el plan original** (ya documentados
como H-6 a H-8 en `docs/plan_fase_7.md`, sección de hallazgos — no volver a descubrirlos): el aviso
visual del guard 403/red de Fase 1 nunca tenía consumidor en la UI (arreglado en 7.C); el modelo
Gemini y la forma de llamar a su API cambiaron desde que se escribió el plan — usar
`gemini-3.5-flash-lite` sobre la API de Interactions (`v1beta/interactions`), no
`gemini-3.1-flash-lite`/`generateContent` (ya implementado así en 7.E); el intercalado "cada 3"
fijo de 7.F.2 (D-9) dejaba las sugerencias sobrantes en bloque, corregido a paso adaptativo.

**Pasos manuales acumulados, pendientes para el desarrollador humano** (ninguno bloquea el trabajo
de código, pero hacen falta para probar la Fase 7 de punta a punta contra Supabase real):
aplicar las migraciones `20250001000008_ai_rate_limits.sql` a `...000010_user_stats_monthly.sql`
(no aplicadas todavía contra un proyecto real); desplegar la Edge Function (`supabase functions
deploy ai-assistant`), configurar el secreto `GEMINI_API_KEY`, y correr `deno test`/`deno check`
sobre `supabase/functions/ai-assistant/` (Deno no está disponible en el entorno del agente, esos
tests nunca se ejecutaron, solo se escribieron) — detalle en `docs/fases/fase_7_e.md`; activar el
Auth Hook "Before User Created" de 7.H en el dashboard y probar ambos caminos de registro contra un
proyecto real — detalle en `docs/fases/fase_7_h.md`; ~~habilitar `pg_cron` y programar `aggregate_monthly_listening_stats()`~~ (HECHO en el rediseño de
Estadísticas: la extensión ya estaba instalada, el job corre a diario y la función se ejecutó y
verificó contra Postgres real). También sigue pendiente 7.D.6 (prueba humana de crossfade en Windows y Android, ver `docs/fases/fase_7_d.md`).

## Otros documentos relevantes

- `docs/plan_fase_7.md` — plan y decisiones de diseño de la **Fase 7** (cola dual, radio/cola
  infinita, funciones de IA con Gemini, auto-skip, crossfade, estadísticas Wrapped). Leer antes de
  tocar cualquier cosa de la Fase 7.
- `docs/plan_buscador_importacion_matcher.md` — plan y estado del buscador/importación/matcher de
  YouTube (Fases 0/A/B/C/D).
- `docs/fases/` — documentos de contexto y decisiones de arquitectura por fase.
- `docs/fuentes_youtube_y_matching.md` — cuándo se usa YouTube y cuándo YouTube Music como
  fuente de candidatos, cómo se rankean (`YtSearchMatcher`) y por qué las portadas de Deezer a
  veces son de una recopilación. Leer antes de tocar `lib/core/extraction/`.
- `docs/matriz_de_pruebas.md` — matriz de pruebas manuales que el humano ejecuta.
