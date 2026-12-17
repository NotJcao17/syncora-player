/// Ronda 15: YouTube frena a ~32 KB/s una petición de audio sin cabecera
/// `Range` y sirve el archivo entero en una fracción de segundo con
/// `bytes=0-` (medido con el cliente VISIONOS). Sin ella, una descarga de 3-4 MB
/// tardaba minutos (ronda 16).
///
/// Solo para URLs de YouTube y sin pisar una `Range` que ya venga. No usar con
/// mpv (Windows): mpv siempre manda la suya y, si ya hay una fija, no pone la
/// de adelantar.
Map<String, String> withYoutubeRange(String url, Map<String, String> headers) {
  final host = Uri.tryParse(url)?.host ?? '';
  if (!host.endsWith('googlevideo.com')) return headers;
  if (headers.keys.any((k) => k.toLowerCase() == 'range')) return headers;
  return {...headers, 'Range': 'bytes=0-'};
}
