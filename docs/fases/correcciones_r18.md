# Decimoctava ronda de correcciones (2026-12-18)

## 403 en todas las canciones hasta reiniciar la app

**Síntoma:** por ratos, todas las canciones en streaming dan "No se pudo iniciar" (403 de YouTube al
abrir el audio). Registro de la PC, por arranque de la app:

| Arranque | Resultado |
|---|---|
| 22:37 | 403 |
| 23:08 | bien, 6 canciones |
| 00:13, 00:14, 00:23 | 403 en todas |
| 00:25 en adelante | bien |

**Qué se sabe:**
- Va con el arranque: dentro de uno, o fallan todas o ninguna. Cada arranque crea una sesión de
  YouTube (instancias de Innertube con su `visitorData`, y cookies) que dura lo que el proceso.
- **No es la IP.** A las 00:16, entre dos arranques malos, `tool/extraction_play_check.dart`
  (proceso aparte, sesión propia, misma IP) extrajo y abrió bien. También se descartó que el
  proveedor saque las conexiones por varias IP (la URL lleva `ip=`): seis consultas a cuatro
  servicios, incluido `redirector.googlevideo.com/report_mapping`, dieron siempre la misma.
- **No probado:** por qué YouTube marca unas sesiones y no otras, ni que la siguiente sesión sea
  buena (00:13, 00:14 y 00:23 fueron tres malas seguidas). Renovar mejora las posibilidades; no
  las garantiza.

**Por qué no se recuperaba sola:** el reintento de la carga (H-R4-3) pide otra URL, pero de la misma
sesión. La renovación que ya existía solo se disparaba con errores de *extracción* ("not a bot" y
`looksLikeSessionRefusal`), y aquí la extracción sale bien: el que falla es el reproductor.

**Arreglo:**
- `_loadStreamWithFreshRetry`: si YouTube rechaza también la URL nueva (`looksRejectedByYoutube`:
  `403` de mpv, o `Source error` de ExoPlayer, que no da el código), se llama a `resetEngine()` y se
  hace un tercer y último intento. Como mucho una vez por minuto, el mismo tope que ante "not a bot".
- `RESET_ENGINE` en el isolate pasa por `YoutubeSessionRefresher`, así que ahora borra también las
  cookies del puente de red (antes solo las instancias, y reiniciar la app borra ambas) y comparte el
  enfriamiento con el "not a bot".
- Tests en `syncora_player_controller_test.dart`, grupo "ronda 18" (dos fallaban sin el arreglo).

**Las descargas no lo usan:** una descarga que reciba 403 falla como antes y se puede reintentar.

## Verificación (2026-12-18)

- Con el isolate real y mpv (`tool/extraction_play_check.dart`): tras `resetEngine()` el registro dice
  "Sesión de YouTube renovada", la extracción siguiente da otra URL y mpv la abre; una segunda
  renovación dentro del minuto se rechaza.
- **Sin ver todavía:** la recuperación con una sesión marcada de verdad (no se puede provocar). Cuando
  pase, el registro de diagnóstico dirá `YouTube también rechazó la URL nueva` y, después, si cargó.
- App **1.4.5** (`v1.4.5`, build 12) publicada; instalada en la PC (arranca y extrae). El teléfono no
  estaba conectado: el APK no se probó en Android, solo se comprobó que lleva la misma firma que el de
  la 1.4.4.
