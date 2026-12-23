import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:mime/mime.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'config.dart';
import 'models.dart';
import 'session_store.dart';
import 'storage_provider.dart';
import 'video_stitcher.dart';

class _PayloadTooLarge implements Exception {
  _PayloadTooLarge(this.maxBytes);
  final int maxBytes;
}

class ReplayServer {
  ReplayServer({
    required this.config,
    required this.storage,
    required this.store,
    required this.stitcher,
  });

  final ServerConfig config;
  final StorageProvider storage;
  final SessionStore store;
  final VideoStitcher stitcher;

  Timer? _cleanupTimer;
  HttpServer? _httpServer;

  bool _remoteEnabled = true;

  RemoteConfig get _currentRemoteConfig => RemoteConfig(
        enabled: _remoteEnabled,
        captureIntervalMs: config.defaultCaptureIntervalMs,
        pixelRatio: config.defaultPixelRatio,
        quality: config.defaultQuality,
        maxStorageMb: config.defaultMaxStorageMb,
        retentionDays: config.retentionDays,
      );

  Handler buildHandler() {
    final router = Router();

    router.get('/health', (Request req) async {
      return _json({
        'status': 'ok',
        'ffmpegAvailable': await stitcher.isFfmpegAvailable(),
        'storage': storage.storageName,
        'retentionDays': config.retentionDays,
        'remoteEnabled': _remoteEnabled,
        'adminAuthEnabled': config.adminApiKey != null,
      });
    });

    // ---- Remote Config ----
    router.get('/v1/config', (Request req) {
      return _json(_currentRemoteConfig.toJson());
    });

    router.patch('/v1/config', (Request req) async {
      if (!_isAuthorizedAdmin(req)) return _unauthorizedAdmin();
      final body = await _readJsonSafe(req);
      if (body == null) return _tooLarge(config.maxJsonBytes);
      if (body['enabled'] is bool) {
        _remoteEnabled = body['enabled'] as bool;
        await store.saveRemoteEnabled(_remoteEnabled);
      }
      return _json(_currentRemoteConfig.toJson());
    });

    // ---- SDK Ingestion Routes (API Key protected) ----
    router.post('/v1/sessions', (Request req) async {
      if (!_isAuthorizedSdk(req)) return _unauthorized();
      final body = await _readJsonSafe(req);
      if (body == null) return _tooLarge(config.maxJsonBytes);

      final sessionId = (body['sessionId'] as String?)?.trim();
      final deviceId = (body['deviceId'] as String?)?.trim();
      if (sessionId == null ||
          sessionId.isEmpty ||
          deviceId == null ||
          deviceId.isEmpty) {
        return _badRequest('sessionId and deviceId are required.');
      }

      final record = SessionRecord(
        sessionId: sessionId,
        deviceId: deviceId,
        userId: body['userId'] as String?,
        platform: body['platform'] as String?,
        appVersion: body['appVersion'] as String?,
        osVersion: body['osVersion'] as String?,
        pushToken: body['pushToken'] as String?,
        startedAtMs: (body['startedAtMs'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch,
        endedAtMs: (body['endedAtMs'] as num?)?.toInt(),
        durationMs: (body['durationMs'] as num?)?.toInt() ?? 0,
        frameCount: (body['frameCount'] as num?)?.toInt() ?? 0,
        sizeBytes: (body['sizeBytes'] as num?)?.toInt() ?? 0,
        status: SessionStatus.localOnly,
        routes: (body['routes'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList() ??
            [],
      );

      try {
        final saved = await store.upsert(record);
        return _json({
          'session': saved.toJson(),
          'uploadRequested': saved.status == SessionStatus.requested ||
              saved.status == SessionStatus.uploading,
          'remoteConfig': _currentRemoteConfig.toJson(),
        });
      } on StateError catch (_) {
        return _json(
          {'error': 'Session ID is owned by a different device.'},
          statusCode: 409,
        );
      }
    });

    router.get('/v1/sessions/pending', (Request req) {
      if (!_isAuthorizedSdk(req)) return _unauthorized();
      final deviceId = req.url.queryParameters['deviceId'] ?? '';
      if (deviceId.isEmpty) {
        return _badRequest('Query parameter deviceId is required.');
      }
      final requestedIds = store.pendingRequestsForDevice(deviceId);
      return _json({
        'deviceId': deviceId,
        'requestedSessionIds': requestedIds,
        'remoteConfig': _currentRemoteConfig.toJson(),
      });
    });

    router.post('/v1/sessions/<id>/frames', (Request req, String id) async {
      if (!_isAuthorizedSdk(req)) return _unauthorized();
      final session = store.getById(id);
      if (session == null) return _notFound('Session not found: $id');

      final fileName = req.url.queryParameters['fileName'] ??
          'frame_${DateTime.now().microsecondsSinceEpoch}.jpg';
      final Uint8List bytes;
      try {
        bytes = await _readBytesLimited(req, config.maxFrameBytes);
      } on _PayloadTooLarge {
        return _tooLarge(config.maxFrameBytes);
      }
      if (bytes.isEmpty) {
        return _badRequest('Empty frame body.');
      }
      if (!_looksLikeAllowedImage(fileName, bytes)) {
        return _badRequest('Unsupported or invalid image payload.');
      }

      try {
        await storage.writeFrame(id, fileName, bytes);
      } on ArgumentError catch (e) {
        return _badRequest(e.message.toString());
      } catch (e, st) {
        stderr.writeln('[ReplayServer] writeFrame failed for $id/$fileName: $e\n$st');
        return _json({'error': 'Storage write failed: $e'}, statusCode: 500);
      }

      // Incremental bookkeeping (O(1)) instead of rescanning the folder per frame.
      session.status = SessionStatus.uploading;
      session.uploadedFrameCount = session.uploadedFrameCount + 1;
      session.sizeBytes = session.sizeBytes + bytes.length;
      try {
        await store.save(session);
      } catch (e) {
        stderr.writeln('[ReplayServer] store.save warning for $id: $e');
      }

      return _json({
        'ok': true,
        'fileName': fileName,
        'uploadedFrameCount': session.uploadedFrameCount,
        'sizeBytes': bytes.length,
      });
    });

    router.post('/v1/sessions/<id>/complete-upload',
        (Request req, String id) async {
      if (!_isAuthorizedSdk(req)) return _unauthorized();
      final session = store.getById(id);
      if (session == null) return _notFound('Session not found: $id');

      final body = await _readJsonSafe(req);
      if (body == null) return _tooLarge(config.maxJsonBytes);

      final rawFrames = body['frames'] as List<dynamic>?;
      if (rawFrames != null) {
        final entries = rawFrames
            .map((e) => FrameEntry.fromJson(e as Map<String, dynamic>))
            .toList();
        await storage.writeManifest(id, entries);
        session.frameCount = entries.length;
      }

      final rawEvents = body['events'] as List<dynamic>?;
      if (rawEvents != null) {
        final events = rawEvents
            .map((e) => ReplayEvent.fromJson(e as Map<String, dynamic>))
            .toList();
        await storage.writeEvents(id, events);
      }

      if (body['durationMs'] is num) {
        session.durationMs = (body['durationMs'] as num).toInt();
      }
      if (body['endedAtMs'] is num) {
        session.endedAtMs = (body['endedAtMs'] as num).toInt();
      }

      // Reconcile accurate totals once per session upload.
      final uploadedFiles = await storage.listFrameFiles(id);
      session.uploadedFrameCount = uploadedFiles.length;
      session.sizeBytes = await storage.getSessionDiskUsageBytes(id);
      session.status = SessionStatus.stitching;
      session.errorMessage = null;
      await store.save(session);

      // Run stitching asynchronously so the mobile upload call finishes immediately.
      unawaited(_runStitchJob(id));

      return _json({
        'ok': true,
        'status': session.status.value,
        'sessionId': id,
      }, statusCode: 202);
    });

    // ---- Dashboard Routes ----
    router.get('/v1/stats', (Request req) {
      if (!_isAuthorizedAdmin(req)) return _unauthorizedAdmin();
      return _json(store.summaryStats());
    });

    router.get('/v1/sessions', (Request req) {
      if (!_isAuthorizedAdmin(req)) return _unauthorizedAdmin();
      final status = req.url.queryParameters['status'];
      final search = req.url.queryParameters['search'];
      final list = store.listAll(status: status, search: search);
      return _json({
        'sessions': list.map((s) => s.toJson()).toList(),
        'stats': store.summaryStats(),
      });
    });

    router.get('/v1/sessions/<id>', (Request req, String id) async {
      if (!_isAuthorizedAdmin(req)) return _unauthorizedAdmin();
      final session = store.getById(id);
      if (session == null) return _notFound('Session not found: $id');
      final frames = await storage.readManifest(id);
      final events = await storage.readEvents(id);
      return _json({
        'session': session.toJson(),
        'frames': frames.map((f) => f.toJson()).toList(),
        'events': events.map((e) => e.toJson()).toList(),
        'videoUrl': session.videoReady ? '/v1/sessions/$id/video' : null,
      });
    });

    router.post('/v1/sessions/<id>/request', (Request req, String id) async {
      if (!_isAuthorizedAdmin(req)) return _unauthorizedAdmin();
      final session = store.getById(id);
      if (session == null) return _notFound('Session not found: $id');
      session.status = SessionStatus.requested;
      session.requestedAtMs = DateTime.now().millisecondsSinceEpoch;
      session.errorMessage = null;
      await store.save(session);

      final hasPushToken = session.pushToken?.isNotEmpty ?? false;
      stdout.writeln(
        '[ReplayServer] Replay requested for $id (device=${session.deviceId}, silentPush=$hasPushToken)',
      );

      return _json({
        'ok': true,
        'session': session.toJson(),
        'pushDispatched': hasPushToken,
        'note': hasPushToken
            ? 'Silent push queued. Fallback poll will also trigger on next app open.'
            : 'Queued for fallback poll. Device will upload on next app launch/foreground.',
      });
    });

    router.get('/v1/sessions/<id>/frames/<fileName>',
        (Request req, String id, String fileName) async {
      if (!_isAuthorizedAdmin(req)) return _unauthorizedAdmin();
      final Uint8List? bytes;
      try {
        bytes = await storage.readFrame(id, fileName);
      } on ArgumentError catch (e) {
        return _badRequest(e.message.toString());
      }
      if (bytes == null) return _notFound('Frame not found');
      final contentType = lookupMimeType(fileName) ?? 'image/jpeg';
      return Response.ok(
        bytes,
        headers: {
          'content-type': contentType,
          'cache-control': 'public, max-age=86400',
        },
      );
    });

    // Proper HTTP Range (206 Partial Content) support for MP4 scrubbing/seeking.
    router.get('/v1/sessions/<id>/video', (Request req, String id) async {
      if (!_isAuthorizedAdmin(req)) return _unauthorizedAdmin();
      final session = store.getById(id);
      if (session == null ||
          !session.videoReady ||
          session.videoFileName == null) {
        return _notFound('Stitched MP4 video not available for this session.');
      }
      final file = await storage.openVideoFile(id, session.videoFileName!);
      if (file == null) return _notFound('Video file missing on storage.');
      final totalLength = await file.length();

      final baseHeaders = {
        'content-type': 'video/mp4',
        'content-disposition': 'inline; filename="replay-$id.mp4"',
        'accept-ranges': 'bytes',
      };

      final rangeHeader = req.headers['range'];
      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final spec = rangeHeader.substring(6).split(',');
        final parts = spec.first.trim().split('-');
        if (parts.length == 2) {
          final start = parts[0].isEmpty ? 0 : int.tryParse(parts[0]);
          final end = parts[1].isEmpty
              ? totalLength - 1
              : int.tryParse(parts[1]);
          if (start != null &&
              end != null &&
              start >= 0 &&
              end >= start &&
              start < totalLength) {
            final clampedEnd = end >= totalLength ? totalLength - 1 : end;
            final chunkLength = clampedEnd - start + 1;
            return Response(
              206,
              body: file.openRead(start, clampedEnd + 1),
              headers: {
                ...baseHeaders,
                'content-length': chunkLength.toString(),
                'content-range': 'bytes $start-$clampedEnd/$totalLength',
              },
            );
          }
          return Response(
            416,
            headers: {'content-range': 'bytes */$totalLength'},
          );
        }
      }

      return Response.ok(
        file.openRead(),
        headers: {
          ...baseHeaders,
          'content-length': totalLength.toString(),
        },
      );
    });

    router.delete('/v1/sessions/<id>', (Request req, String id) async {
      if (!_isAuthorizedAdmin(req)) return _unauthorizedAdmin();
      final deleted = await store.delete(id);
      if (!deleted) return _notFound('Session not found: $id');
      return _json({'ok': true, 'deleted': id});
    });

    router.post('/v1/maintenance/cleanup', (Request req) async {
      if (!_isAuthorizedAdmin(req)) return _unauthorizedAdmin();
      final count = await store.sweepExpired();
      return _json({'ok': true, 'deletedExpiredSessions': count});
    });

    return const Pipeline()
        .addMiddleware(logRequests())
        .addMiddleware(_corsMiddleware())
        .addHandler(router.call);
  }

  Future<void> _runStitchJob(String sessionId) async {
    final session = store.getById(sessionId);
    if (session == null) return;
    try {
      final result = await stitcher.stitchSession(sessionId);
      if (!result.success) {
        session.status = SessionStatus.failed;
        session.errorMessage = result.message;
      } else if (result.usedFfmpeg && result.videoFileName != null) {
        session.status = SessionStatus.ready;
        session.videoReady = true;
        session.videoFileName = result.videoFileName;
        session.errorMessage = null;
      } else {
        session.status = SessionStatus.readyFrames;
        session.videoReady = false;
        session.errorMessage = result.message;
      }
      session.sizeBytes = await storage.getSessionDiskUsageBytes(sessionId);
      await store.save(session);
    } catch (e) {
      session.status = SessionStatus.failed;
      session.errorMessage = e.toString();
      await store.save(session);
    }
  }

  Future<void> start() async {
    await store.init();
    _remoteEnabled = await store.loadRemoteEnabled(fallback: true);

    if (config.isDefaultApiKey) {
      stderr.writeln(
        '[ReplayServer] WARNING: Using default REPLAY_API_KEY. Set REPLAY_API_KEY in production.',
      );
    }
    if (config.adminApiKey == null) {
      stderr.writeln(
        '[ReplayServer] WARNING: ADMIN_API_KEY is unset; dashboard routes are open (dev mode).',
      );
    }

    final swept = await store.sweepExpired();
    if (swept > 0) {
      stdout.writeln(
        '[ReplayServer] Startup cleanup removed $swept expired sessions.',
      );
    }

    _cleanupTimer = Timer.periodic(
      Duration(minutes: config.cleanupIntervalMinutes),
      (_) async {
        final removed = await store.sweepExpired();
        if (removed > 0) {
          stdout.writeln(
            '[ReplayServer] Retention sweep removed $removed expired sessions.',
          );
        }
      },
    );

    _httpServer = await shelf_io.serve(
      buildHandler(),
      config.host,
      config.port,
    );
    stdout.writeln(
      '[ReplayServer] Listening on http://${_httpServer!.address.host}:${_httpServer!.port}',
    );
    stdout.writeln(
      '[ReplayServer] FFmpeg available: ${await stitcher.isFfmpegAvailable()} | Retention: ${config.retentionDays} days',
    );
  }

  Future<void> stop() async {
    _cleanupTimer?.cancel();
    await _httpServer?.close(force: true);
  }

  bool _isAuthorizedSdk(Request req) {
    final key = req.headers['x-api-key'];
    return key != null && key == config.apiKey;
  }

  bool _isAuthorizedAdmin(Request req) {
    final configured = config.adminApiKey;
    if (configured == null) return true; // Local dev mode when unset.
    final headerKey = req.headers['x-admin-key'];
    if (headerKey == configured) return true;
    final auth = req.headers['authorization'];
    if (auth != null && auth.startsWith('Bearer ')) {
      return auth.substring(7).trim() == configured;
    }
    // Allow query param on GET media tags (<img>, <video>, <a download>).
    if (req.method == 'GET') {
      final qp = req.url.queryParameters['adminKey'];
      if (qp != null && qp == configured) return true;
    }
    return false;
  }

  bool _looksLikeAllowedImage(String fileName, Uint8List bytes) {
    final lower = fileName.toLowerCase();
    // JPEG magic: FF D8 FF
    if ((lower.endsWith('.jpg') || lower.endsWith('.jpeg')) &&
        bytes.length >= 3) {
      return bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF;
    }
    // PNG magic: 89 50 4E 47
    if (lower.endsWith('.png') && bytes.length >= 4) {
      return bytes[0] == 0x89 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x4E &&
          bytes[3] == 0x47;
    }
    // WebP magic: RIFF....WEBP
    if (lower.endsWith('.webp') && bytes.length >= 12) {
      return bytes[0] == 0x52 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46 &&
          bytes[3] == 0x46 &&
          bytes[8] == 0x57 &&
          bytes[9] == 0x45 &&
          bytes[10] == 0x42 &&
          bytes[11] == 0x50;
    }
    return false;
  }

  Middleware _corsMiddleware() {
    final origin = config.allowedOrigins;
    final corsHeaders = {
      'Access-Control-Allow-Origin': origin,
      'Access-Control-Allow-Methods': 'GET, POST, PUT, PATCH, DELETE, OPTIONS',
      'Access-Control-Allow-Headers':
          'Origin, Content-Type, X-API-Key, X-Admin-Key, Authorization, Range',
      'Access-Control-Expose-Headers': 'Content-Range, Accept-Ranges',
    };
    return (Handler inner) {
      return (Request req) async {
        if (req.method == 'OPTIONS') {
          return Response.ok('', headers: corsHeaders);
        }
        final res = await inner(req);
        return res.change(headers: corsHeaders);
      };
    };
  }

  Future<Map<String, dynamic>?> _readJsonSafe(Request req) async {
    try {
      final bytes = await _readBytesLimited(req, config.maxJsonBytes);
      if (bytes.isEmpty) return {};
      final raw = utf8.decode(bytes).trim();
      if (raw.isEmpty) return {};
      return jsonDecode(raw) as Map<String, dynamic>;
    } on _PayloadTooLarge {
      return null;
    }
  }

  Future<Uint8List> _readBytesLimited(Request req, int maxBytes) async {
    final builder = BytesBuilder(copy: false);
    int total = 0;
    await for (final chunk in req.read()) {
      total += chunk.length;
      if (total > maxBytes) {
        throw _PayloadTooLarge(maxBytes);
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Response _json(Map<String, dynamic> body, {int statusCode = 200}) {
    return Response(
      statusCode,
      body: jsonEncode(body),
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }

  Response _badRequest(String msg) => _json({'error': msg}, statusCode: 400);
  Response _tooLarge(int maxBytes) =>
      _json({'error': 'Payload exceeds limit ($maxBytes bytes).'},
          statusCode: 413);
  Response _unauthorized() =>
      _json({'error': 'Invalid or missing X-API-Key header.'}, statusCode: 401);
  Response _unauthorizedAdmin() =>
      _json({'error': 'Invalid or missing admin credentials.'},
          statusCode: 401);
  Response _notFound(String msg) => _json({'error': msg}, statusCode: 404);
}
