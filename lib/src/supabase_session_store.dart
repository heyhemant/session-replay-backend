import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'models.dart';
import 'session_store.dart';

/// Postgres-backed [SessionStore] using Supabase's REST API (`/rest/v1/...`).
/// Keeps the fast in-memory index warm for reads while persisting every write,
/// delete, retention sweep, and remote kill-switch toggle durably over HTTPS.
class SupabaseSessionStore extends SessionStore {
  SupabaseSessionStore({
    required super.dataDir,
    required super.storage,
    required super.retentionDays,
    required String supabaseUrl,
    required this.serviceKey,
    http.Client? client,
  })  : _baseUrl = supabaseUrl.endsWith('/')
            ? supabaseUrl.substring(0, supabaseUrl.length - 1)
            : supabaseUrl,
        _client = client ?? http.Client();

  final String _baseUrl;
  final String serviceKey;
  final http.Client _client;

  Map<String, String> _headers({String? prefer}) => {
        'apikey': serviceKey,
        'Authorization': 'Bearer $serviceKey',
        'Content-Type': 'application/json',
        if (prefer != null) 'Prefer': prefer,
      };

  Uri _sessionsUri([Map<String, String>? query]) =>
      Uri.parse('$_baseUrl/rest/v1/sessions').replace(queryParameters: query);

  Uri _configUri([Map<String, String>? query]) =>
      Uri.parse('$_baseUrl/rest/v1/remote_config').replace(queryParameters: query);

  @override
  Future<void> init() async {
    await storage.init();
    try {
      final res = await _client
          .get(
            _sessionsUri({'select': '*', 'order': 'started_at_ms.desc'}),
            headers: _headers(),
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        final rows = jsonDecode(res.body) as List<dynamic>;
        for (final row in rows) {
          final record = _fromRow(row as Map<String, dynamic>);
          putInMemory(record);
        }
      } else {
        stderr.writeln(
          '[SupabaseSessionStore] Failed to load sessions (${res.statusCode}): ${res.body}',
        );
      }
    } catch (e) {
      stderr.writeln('[SupabaseSessionStore] init error: $e');
    }
  }

  @override
  Future<SessionRecord> upsert(SessionRecord incoming) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final existing = getById(incoming.sessionId);
    final SessionRecord saved;
    if (existing == null) {
      incoming.createdAtMs ??= now;
      incoming.updatedAtMs = now;
      saved = incoming;
    } else {
      if (existing.deviceId != incoming.deviceId) {
        throw StateError('device_mismatch');
      }
      existing.userId = incoming.userId ?? existing.userId;
      existing.platform = incoming.platform ?? existing.platform;
      existing.appVersion = incoming.appVersion ?? existing.appVersion;
      existing.osVersion = incoming.osVersion ?? existing.osVersion;
      existing.pushToken = incoming.pushToken ?? existing.pushToken;
      if (incoming.endedAtMs != null) existing.endedAtMs = incoming.endedAtMs;
      if (incoming.durationMs > existing.durationMs) {
        existing.durationMs = incoming.durationMs;
      }
      if (incoming.frameCount > existing.frameCount) {
        existing.frameCount = incoming.frameCount;
      }
      if (incoming.sizeBytes > existing.sizeBytes) {
        existing.sizeBytes = incoming.sizeBytes;
      }
      if (incoming.routes.isNotEmpty) {
        existing.routes = incoming.routes;
      }
      existing.updatedAtMs = now;
      saved = existing;
    }
    putInMemory(saved);
    await _upsertRemote(saved);
    return saved;
  }

  @override
  Future<void> save(SessionRecord record) async {
    record.updatedAtMs = DateTime.now().millisecondsSinceEpoch;
    putInMemory(record);
    await _upsertRemote(record);
  }

  @override
  Future<bool> delete(String sessionId) async {
    final ok = await super.delete(sessionId);
    if (ok) {
      try {
        await _client
            .delete(
              _sessionsUri({'session_id': 'eq.$sessionId'}),
              headers: _headers(),
            )
            .timeout(const Duration(seconds: 10));
      } catch (e) {
        stderr.writeln('[SupabaseSessionStore] delete error: $e');
      }
    }
    return ok;
  }

  @override
  Future<int> sweepExpired() async {
    final cutoffMs = DateTime.now()
        .subtract(Duration(days: retentionDays))
        .millisecondsSinceEpoch;
    final count = await super.sweepExpired();
    if (count > 0) {
      try {
        await _client
            .delete(
              _sessionsUri({'created_at_ms': 'lt.$cutoffMs'}),
              headers: _headers(),
            )
            .timeout(const Duration(seconds: 15));
      } catch (e) {
        stderr.writeln('[SupabaseSessionStore] sweep error: $e');
      }
    }
    return count;
  }

  @override
  Future<bool> loadRemoteEnabled({bool fallback = true}) async {
    try {
      final res = await _client
          .get(
            _configUri({'id': 'eq.1', 'select': 'enabled'}),
            headers: _headers(),
          )
          .timeout(const Duration(seconds: 10));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        final rows = jsonDecode(res.body) as List<dynamic>;
        if (rows.isNotEmpty) {
          final map = rows.first as Map<String, dynamic>;
          return (map['enabled'] as bool?) ?? fallback;
        }
      }
    } catch (_) {}
    return fallback;
  }

  @override
  Future<void> saveRemoteEnabled(bool enabled) async {
    try {
      await _client
          .post(
            _configUri({'on_conflict': 'id'}),
            headers: _headers(prefer: 'resolution=merge-duplicates'),
            body: jsonEncode({
              'id': 1,
              'enabled': enabled,
              'updated_at_ms': DateTime.now().millisecondsSinceEpoch,
            }),
          )
          .timeout(const Duration(seconds: 10));
    } catch (e) {
      stderr.writeln('[SupabaseSessionStore] saveRemoteEnabled error: $e');
    }
  }

  Future<void> _upsertRemote(SessionRecord r) async {
    try {
      await _client
          .post(
            _sessionsUri({'on_conflict': 'session_id'}),
            headers: _headers(prefer: 'resolution=merge-duplicates'),
            body: jsonEncode(_toRow(r)),
          )
          .timeout(const Duration(seconds: 10));
    } catch (e) {
      stderr.writeln('[SupabaseSessionStore] upsert error: $e');
    }
  }

  Map<String, dynamic> _toRow(SessionRecord r) => {
        'session_id': r.sessionId,
        'device_id': r.deviceId,
        'user_id': r.userId,
        'platform': r.platform,
        'app_version': r.appVersion,
        'os_version': r.osVersion,
        'push_token': r.pushToken,
        'started_at_ms': r.startedAtMs,
        'ended_at_ms': r.endedAtMs,
        'duration_ms': r.durationMs,
        'frame_count': r.frameCount,
        'uploaded_frame_count': r.uploadedFrameCount,
        'size_bytes': r.sizeBytes,
        'status': r.status.value,
        'requested_at_ms': r.requestedAtMs,
        'video_ready': r.videoReady,
        'video_file_name': r.videoFileName,
        'error_message': r.errorMessage,
        'routes': r.routes,
        'created_at_ms': r.createdAtMs ?? DateTime.now().millisecondsSinceEpoch,
        'updated_at_ms': r.updatedAtMs ?? DateTime.now().millisecondsSinceEpoch,
      };

  SessionRecord _fromRow(Map<String, dynamic> row) => SessionRecord(
        sessionId: row['session_id'] as String,
        deviceId: (row['device_id'] as String?) ?? 'unknown',
        userId: row['user_id'] as String?,
        platform: row['platform'] as String?,
        appVersion: row['app_version'] as String?,
        osVersion: row['os_version'] as String?,
        pushToken: row['push_token'] as String?,
        startedAtMs: (row['started_at_ms'] as num?)?.toInt() ?? 0,
        endedAtMs: (row['ended_at_ms'] as num?)?.toInt(),
        durationMs: (row['duration_ms'] as num?)?.toInt() ?? 0,
        frameCount: (row['frame_count'] as num?)?.toInt() ?? 0,
        uploadedFrameCount:
            (row['uploaded_frame_count'] as num?)?.toInt() ?? 0,
        sizeBytes: (row['size_bytes'] as num?)?.toInt() ?? 0,
        status: SessionStatus.fromValue(row['status'] as String?),
        requestedAtMs: (row['requested_at_ms'] as num?)?.toInt(),
        videoReady: (row['video_ready'] as bool?) ?? false,
        videoFileName: row['video_file_name'] as String?,
        errorMessage: row['error_message'] as String?,
        routes: (row['routes'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList() ??
            [],
        createdAtMs: (row['created_at_ms'] as num?)?.toInt(),
        updatedAtMs: (row['updated_at_ms'] as num?)?.toInt(),
      );
}
