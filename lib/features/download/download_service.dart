import 'dart:async';
import 'dart:io';
import 'package:connectivity_plus/connectivity_plus.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/cache/cover_cache_service.dart';
import '../../core/diagnostics/diagnostic_log.dart';
import '../../core/extraction/extraction_service.dart';
import '../../core/extraction/models/extraction_request.dart';
import '../../core/extraction/models/extraction_result.dart';
import '../../core/extraction/youtube_range.dart';
import '../../core/utils/contributor_resolver.dart';

import 'package:drift/drift.dart';
import '../../data/apis/deezer_provider.dart';
import '../../data/local_db/daos/downloaded_track_dao.dart';
import '../../data/local_db/syncora_database.dart';

import '../player/player_models.dart';
import 'models/download_quality.dart';
import 'services/download_quality_storage.dart';
import '../../core/storage/app_storage.dart';


class DownloadException implements Exception {
  final String message;
  DownloadException(this.message);
  @override
  String toString() => message;
}

enum DownloadState { pending, extracting, downloading, done, failed, cancelled }

class DownloadProgress {
  final int trackId;
  final double progress;
  final DownloadState state;
  final String? error;

  DownloadProgress({
    required this.trackId,
    required this.progress,
    required this.state,
    this.error,
  });
}

class DownloadBatchResult {
  final int totalCount;
  final int pendingCount;
  final int successCount;
  final int failedCount;
  final int alreadyDownloadedCount;
  final List<String> errors;

  const DownloadBatchResult({
    required this.totalCount,
    this.pendingCount = 0,
    required this.successCount,
    required this.failedCount,
    this.alreadyDownloadedCount = 0,
    required this.errors,
  });

  bool get isSuccess => failedCount == 0;
}

class DownloadService {
  final DownloadedTrackDao dao;
  final ExtractionService extractionService;
  final CoverCacheService coverCacheService;
  final Ref? ref;

  DownloadedTrackDao get _dao => dao;
  ExtractionService get _extractionService => extractionService;
  CoverCacheService get _coverCacheService => coverCacheService;
  Ref? get _ref => ref;

  bool _isWifiOnly = true;
  final StreamController<DownloadProgress> _progressController =
      StreamController<DownloadProgress>.broadcast();

  final Map<int, bool> _activeCancelTokens = {};

  DownloadService({
    required this.dao,
    required this.extractionService,
    required this.coverCacheService,
    this.ref,
  });

  Stream<DownloadProgress> get progressStream => _progressController.stream;

  void setWifiOnly(bool wifiOnly) {
    _isWifiOnly = wifiOnly;
  }

  bool get wifiOnly => _isWifiOnly;

  bool get _isTestEnv => Platform.environment.containsKey('FLUTTER_TEST');

  void dispose() {
    _progressController.close();
  }

  Future<void> _checkWifiGuard() async {
    if (!_isWifiOnly) return;
    if (_isTestEnv || kIsWeb) return;
    // En escritorio (Windows / macOS / Linux), no bloquear descargas con el guard de WiFi
    if (!kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      return;
    }

    final connectivityResults = await Connectivity().checkConnectivity();
    final isAllowed = connectivityResults.contains(ConnectivityResult.wifi) ||
        connectivityResults.contains(ConnectivityResult.ethernet);
    if (!isAllowed) {
      throw DownloadException('Solo se permiten descargas con WiFi o Ethernet activo.');
    }
  }

  Future<String> _getAudioDir() async {
    if (kIsWeb) return '';
    final base = (await appDataDirectory()).path;
    final dir = Directory('$base/syncora/downloads');
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir.path;
  }

  /// Descargas en curso por `trackId` (ronda 4, H-R4-10).
  final Map<int, Future<bool>> _inFlight = {};

  /// Descarga [track], o se une a la descarga que ya esté en curso para esa
  /// misma pista.
  ///
  /// Sin este cerrojo, dos lotes lanzados desde pantallas distintas (la misma
  /// canción en dos playlists) pasaban los dos el chequeo de "ya descargada"
  /// y escribían a la vez el mismo `{trackId}.mp4`, con riesgo de dejarlo
  /// corrupto. El segundo llamador ahora espera y recibe el mismo resultado.
  Future<bool> downloadTrack(SyncoraTrack track) {
    final id = track.deezerId;
    return _inFlight[id] ??= _downloadTrackExclusive(track);
  }

  Future<bool> _downloadTrackExclusive(SyncoraTrack track) async {
    try {
      return await _downloadTrackUnlocked(track);
    } finally {
      _inFlight.remove(track.deezerId);
    }
  }

  Future<bool> _downloadTrackUnlocked(SyncoraTrack track) async {
    await _checkWifiGuard();

    final existing = await _dao.getByTrackId(track.deezerId);
    if (existing != null && existing.downloadState == 2) {
      return true; // Ya descargado
    }

    _activeCancelTokens[track.deezerId] = false;

    // Resolver colaboradores completos antes de persistir — `/search` no los trae,
    // solo `/track/{id}`. Se pide una única vez aquí, no durante la navegación.
    final contributors = _ref != null
        ? await resolveTrackContributors(_ref!.read(deezerApiProvider), track)
        : <SyncoraArtistRef>[];
    final contributorsJson = SyncoraArtistRef.encodeList(contributors);

    // 1. Insertar estado pendiente / descargando en DB
    final audioDir = await _getAudioDir();
    final localAudioPath = '$audioDir/${track.deezerId}.mp4';

    await _dao.insertOrUpdate(
      DownloadedTracksCompanion.insert(
        trackId: track.deezerId,
        artistId: track.artistId ?? 0,
        albumId: track.albumId ?? 0,
        title: track.title,
        artistName: track.artist,
        albumName: track.album ?? '',
        coverUrl: track.coverUrl,
        localAudioPath: localAudioPath,
        durationMs: track.duration?.inMilliseconds ?? 0,
        genre: Value(track.genre),
        contributorsJson: Value(contributorsJson),
        downloadState: const Value(1), // downloading
      ),

    );

    _progressController.add(
      DownloadProgress(
        trackId: track.deezerId,
        progress: 0.05,
        state: DownloadState.extracting,
      ),
    );

    try {
      // 2. Extraer URL de YouTube con calidad de audio configurada
      final targetId = (track.youtubeVideoId != null && track.youtubeVideoId!.isNotEmpty)
          ? track.youtubeVideoId!
          : track.id;

      final downloadQuality = _ref?.read(downloadQualityProvider) ?? DownloadQuality.high;

      final result = await _extractionService.extractUrl(
        targetId,
        trackTitle: track.title,
        trackArtist: track.artist,
        durationSeconds: ((track.duration?.inMilliseconds ?? 0) / 1000).round(),
        priority: ExtractionPriority.download,
        quality: downloadQuality.name,
      );

      if (_activeCancelTokens[track.deezerId] == true) {
        await _handleCancelled(track.deezerId);
        return false;
      }

      if (result is! ExtractionSuccess) {
        final String errorMsg = (result is ExtractionFailure)
            ? (result.message ?? 'Falló la extracción de YouTube')
            : 'Falló la extracción de YouTube';
        await _handleFailed(track.deezerId, errorMsg);
        return false;
      }

      final streamUrl = result.streamUrl;
      final headers = result.headers;

      _progressController.add(
        DownloadProgress(
          trackId: track.deezerId,
          progress: 0.2,
          state: DownloadState.downloading,
        ),
      );

      // 3. Descargar portada
      String? localCoverPath;
      try {
        localCoverPath = await _coverCacheService.downloadAndCacheCover(
          track.coverUrl,
          track.deezerId,
        );
      } catch (_) {}

      if (_activeCancelTokens[track.deezerId] == true) {
        await _handleCancelled(track.deezerId);
        return false;
      }

      // 4. Descargar archivo de audio
      int fileSize = 0;
      if (_isTestEnv || kIsWeb) {
        final f = File(localAudioPath);
        f.writeAsStringSync('mock_audio_content_${track.deezerId}');
        fileSize = f.lengthSync();
      } else {
        final file = File(localAudioPath);
        final client = HttpClient();
        try {
          final started = DateTime.now();
          final request = await client.getUrl(Uri.parse(streamUrl));
          // Ronda 16: sin `Range`, YouTube servía las descargas a ~32 KB/s
          // (minutos por canción). Ver [withYoutubeRange].
          withYoutubeRange(streamUrl, headers).forEach((key, value) {
            request.headers.set(key, value);
          });

          final response = await request.close();

          if (response.statusCode == 200 || response.statusCode == 206) {
            final sink = file.openWrite();
            final totalBytes = response.contentLength;
            int receivedBytes = 0;

            await for (final chunk in response) {
              if (_activeCancelTokens[track.deezerId] == true) {
                await sink.close();
                if (file.existsSync()) file.deleteSync();
                await _handleCancelled(track.deezerId);
                return false;
              }
              sink.add(chunk);
              receivedBytes += chunk.length;
              if (totalBytes > 0) {
                _progressController.add(
                  DownloadProgress(
                    trackId: track.deezerId,
                    progress: 0.2 + (receivedBytes / totalBytes * 0.75),
                    state: DownloadState.downloading,
                  ),
                );
              }
            }
            await sink.close();
            fileSize = file.lengthSync();
            final secs = DateTime.now().difference(started).inMilliseconds / 1000;
            DiagnosticLog.add('[Download] "${track.title}": ${(fileSize / 1024).round()} KB en '
                '${secs.toStringAsFixed(1)} s (HTTP ${response.statusCode}).');
          } else {
            await _handleFailed(track.deezerId, 'Error HTTP ${response.statusCode}');
            return false;
          }
        } catch (e) {
          await _handleFailed(track.deezerId, e.toString());
          return false;
        } finally {
          client.close();
        }
      }


      // 5. Actualizar estado completado en DB
      await _dao.insertOrUpdate(
        DownloadedTracksCompanion.insert(
          trackId: track.deezerId,
          artistId: track.artistId ?? 0,
          albumId: track.albumId ?? 0,
          title: track.title,
          artistName: track.artist,
          albumName: track.album ?? '',
          coverUrl: track.coverUrl,
          localCoverPath: Value(localCoverPath),
          localAudioPath: localAudioPath,
          durationMs: track.duration?.inMilliseconds ?? 0,
          genre: Value(track.genre),
          contributorsJson: Value(contributorsJson),
          fileSizeBytes: Value(fileSize),
          downloadState: const Value(2), // done
        ),
      );


      _progressController.add(
        DownloadProgress(
          trackId: track.deezerId,
          progress: 1.0,
          state: DownloadState.done,
        ),
      );
      return true;
    } catch (e) {
      if (_activeCancelTokens[track.deezerId] == true) {
        await _handleCancelled(track.deezerId);
      } else {
        await _handleFailed(track.deezerId, e.toString());
      }
      return false;
    } finally {
      _activeCancelTokens.remove(track.deezerId);
    }
  }

  Future<DownloadBatchResult> downloadTracks(List<SyncoraTrack> tracks, {String? groupLabel}) async {
    await _checkWifiGuard();

    int successCount = 0;
    int failedCount = 0;
    int alreadyDownloadedCount = 0;
    final List<String> errors = [];

    final List<SyncoraTrack> tracksToDownload = [];
    for (final track in tracks) {
      final existing = await _dao.getByTrackId(track.deezerId);
      if (existing != null && existing.downloadState == 2) {
        alreadyDownloadedCount++;
        successCount++;
        continue; // Saltar si ya descargado
      }
      tracksToDownload.add(track);
    }

    for (final track in tracksToDownload) {
      try {
        final success = await downloadTrack(track);
        if (success) {
          successCount++;
        } else {
          failedCount++;
          final updated = await _dao.getByTrackId(track.deezerId);
          errors.add('${track.title}: ${updated?.downloadState == 3 ? "Error en la descarga" : "Descarga cancelada"}');
        }
      } catch (e) {
        if (e is DownloadException) rethrow;
        failedCount++;
        errors.add('${track.title}: $e');
      }
    }

    return DownloadBatchResult(
      totalCount: tracks.length,
      pendingCount: tracksToDownload.length,
      successCount: successCount,
      failedCount: failedCount,
      alreadyDownloadedCount: alreadyDownloadedCount,
      errors: errors,
    );
  }

  Future<void> cancelDownload(int trackId) async {
    _activeCancelTokens[trackId] = true;
    await _handleCancelled(trackId);
  }

  Future<void> cancelAll() async {
    for (final id in _activeCancelTokens.keys) {
      _activeCancelTokens[id] = true;
      await _handleCancelled(id);
    }
  }

  Future<void> cleanupInterruptedDownloads() async {
    try {
      final allDownloaded = await _dao.getAll();
      for (final track in allDownloaded) {
        if (track.downloadState == 1) {
          // Interrumpido mientras descargaba
          if (!kIsWeb && !_isTestEnv) {
            try {
              final file = File(track.localAudioPath);
              if (file.existsSync()) {
                file.deleteSync();
              }
            } catch (_) {}
          }
          await _dao.deleteByTrackId(track.trackId);
        } else if (track.downloadState == 2) {
          // Estado completo pero archivo inexistente o vacío
          if (!kIsWeb && !_isTestEnv) {
            try {
              final file = File(track.localAudioPath);
              if (!file.existsSync() || file.lengthSync() == 0) {
                await _dao.deleteByTrackId(track.trackId);
              }
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _handleCancelled(int trackId) async {
    final existing = await _dao.getByTrackId(trackId);
    if (existing != null) {
      if (existing.localAudioPath.isNotEmpty) {
        final file = File(existing.localAudioPath);
        if (file.existsSync()) {
          try { file.deleteSync(); } catch (_) {}
        }
      }
      await _dao.insertOrUpdate(
        DownloadedTracksCompanion.insert(
          trackId: trackId,
          artistId: existing.artistId,
          albumId: existing.albumId,
          title: existing.title,
          artistName: existing.artistName,
          albumName: existing.albumName,
          coverUrl: existing.coverUrl,
          localAudioPath: existing.localAudioPath,
          durationMs: existing.durationMs,
          contributorsJson: Value(existing.contributorsJson),
          downloadState: const Value(4), // cancelled
        ),
      );
    }
    _progressController.add(
      DownloadProgress(
        trackId: trackId,
        progress: 0.0,
        state: DownloadState.cancelled,
      ),
    );
  }

  Future<void> _handleFailed(int trackId, String error) async {
    final existing = await _dao.getByTrackId(trackId);
    if (existing != null) {
      if (existing.localAudioPath.isNotEmpty) {
        final file = File(existing.localAudioPath);
        if (file.existsSync()) {
          try { file.deleteSync(); } catch (_) {}
        }
      }
      await _dao.insertOrUpdate(
        DownloadedTracksCompanion.insert(
          trackId: trackId,
          artistId: existing.artistId,
          albumId: existing.albumId,
          title: existing.title,
          artistName: existing.artistName,
          albumName: existing.albumName,
          coverUrl: existing.coverUrl,
          localAudioPath: existing.localAudioPath,
          durationMs: existing.durationMs,
          contributorsJson: Value(existing.contributorsJson),
          downloadState: const Value(3), // failed
        ),
      );
    }
    _progressController.add(
      DownloadProgress(
        trackId: trackId,
        progress: 0.0,
        state: DownloadState.failed,
        error: error,
      ),
    );
  }
}
