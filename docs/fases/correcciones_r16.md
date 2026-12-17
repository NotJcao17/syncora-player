# Decimosexta ronda de correcciones (2026-12-17)

Después de la 1.4.2. Tres reportes del usuario: descargas que tardan minutos por canción, una vez
~15 s de espera al abrir la app antes de que sonara, y la franja negra en la barra de gestos.

## Descargas de minutos por canción

**Causa:** el descargador (`DownloadService`) pedía el audio sin cabecera `Range`. Con el cliente
VISIONOS (ronda 15), YouTube sirve esas peticiones a ~32 KB/s (medido: ~950 KB en 30 s); con
`Range: bytes=0-` el archivo entero llega en menos de 0,2 s. Una canción de 3-4 MB tardaba 2 min
o más. En la 1.4.2 la cabecera se agregó solo al reproductor de Android (`JustAudioEngine`), no al
descargador, que hace su propia petición con `HttpClient`.

**Arreglo:** `withYoutubeRange` pasó a `lib/core/extraction/youtube_range.dart` y la usan el
descargador (Android y Windows: es una petición HTTP normal, no mpv) y `JustAudioEngine`. El
registro de diagnóstico anota cada descarga: `[Download] "título": N KB en X s (HTTP 206)`.

## ~15 s al abrir antes de que sonara

**No se encontró en el registro.** Todas las extracciones de esos días tardan 1-3 s y la PC no
tiene registros desde el 2026-12-09. El registro no decía cuándo se pidió play, así que no se
podía medir. Ahora `play()` anota `[Play] Play pedido (...)`; la próxima vez que pase, la
diferencia hasta `[Play] Comando play() entregado` o `Fuente local cargada` dice dónde se va el
tiempo. Visto de paso: un "not a bot" pasajero el 2026-12-17 01:04 (VISIONOS, ANDROID y WEB); la
misma canción cargó bien 30 s después.

## Franja negra en la barra de gestos

**Causa (verificada en código, sin reproducir: el teléfono estaba bloqueado):**
`AudioServiceActivity` reutiliza un motor de Flutter guardado (`AudioServicePlugin.getFlutterEngine`)
que sobrevive a la ventana. Si Android destruye la ventana (salir con "atrás", memoria) y la app se
vuelve a abrir, la ventana nueva viene sin edge-to-edge. `main.dart` lo ponía una sola vez al
arrancar Dart, y Flutter solo vuelve a mandar el *estilo* de las barras al separarse la ventana
(`SystemChrome.handleAppLifecycleStateChanged` borra `_latestStyle` en `detached`), no el *modo*.
Sin edge-to-edge, `viewPadding.bottom` es 0, la barra de la app no se estira y la franja la pinta
el sistema.

**Arreglo:** `EdgeToEdgeKeeper` (`lib/core/layout/edge_to_edge_keeper.dart`) vuelve a llamar
`SystemChrome.setEnabledSystemUIMode(edgeToEdge)` en cada `resumed` (solo Android). Es idempotente
y barato. Test en `test/core/layout/edge_to_edge_keeper_test.dart`.

## Verificación en el teléfono (2026-12-17)

- Descargas: `[Download] "Columbia": 2942 KB en 0.3 s (HTTP 206)`, y así las cinco probadas
  (0,3-0,8 s por archivo; ~4 s por canción con la extracción). Antes, minutos.
- Franja negra: reproducida con la 1.4.2 (música sonando → "atrás" → `detached` → reabrir sin
  `Inicio de la app` → franja negra). Con el arreglo, mismo camino y la franja sale del color de
  la app. Ojo al probar: con la música en pausa "atrás" mata Dart y la app arranca de cero (pasa
  por `main`), así que ese camino no reproduce el fallo.

## Publicación

App **1.4.3** (`v1.4.3`, build 10), instalada y probada en el teléfono y en Windows el 2026-12-17.
`FALLBACK_VERSION` de la web en 1.4.3. Sin cambios en el motor (sigue el 202612100140 por OTA).
