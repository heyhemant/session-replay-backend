import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'models.dart';
import 'storage_provider.dart';

/// Fast in-memory session index with atomic JSON persistence.
/// For multi-instance production deployments, replace with Postgres (Serverpod / pg).
class SessionStore {
  SessionStore({
    required this.dataDir,
    required this.storage,
    required this.retentionDays,
  });

  final String dataDir;
  final StorageProvider storage;
  final int retentionDays;

  final Map<String, SessionRecord> _sessions = {};
  File get _indexFile => File(p.join(dataDir, 'sessions.json'));
  bool _saving = false;
  bool _dirty = false;

  Future<void> init() async {
    await Directory(dataDir).create(recursive: true);
    await storage.init();
    if (await _indexFile.exists()) {
      try {
        final raw = await _indexFile.readAsString();
        final list = jsonDecode(raw) as List<dynamic>;
        for (final item in list) {
          final record =
              SessionRecord.fromJson(item as Map<String, dynamic>);
          _sessions[record.sessionId] = record;
        }
      } catch (e) {
        stderr.writeln('[SessionStore] Failed to load index: $e');
      }
    }
  }

  List<SessionRecord> listAll({String? status, String? search}) {
    var items = _sessions.values.toList();
    if (status != null && status.isNotEmpty && status != 'ALL') {
      items = items.where((s) => s.status.value == status).toList();
    }
    if (search != null && search.trim().isNotEmpty) {
      final q = search.trim().toLowerCase();
      items = items.where((s) {
        return s.sessionId.toLowerCase().contains(q) ||
            (s.userId?.toLowerCase().contains(q) ?? false) ||
            s.deviceId.toLowerCase().contains(q) ||
            s.routes.any((r) => r.toLowerCase().contains(q));
      }).toList();
    }
    items.sort((a, b) => b.startedAtMs.compareTo(a.startedAtMs));
    return items;
  }

  SessionRecord? getById(String sessionId) => _sessions[sessionId];

  List<String> pendingRequestsForDevice(String deviceId) {
    return _sessions.values
        .where((s) =>
            s.deviceId == deviceId &&
            (s.status == SessionStatus.requested ||
                s.status == SessionStatus.uploading))
        .map((s) => s.sessionId)
        .toList();
  }

  Future<SessionRecord> upsert(SessionRecord incoming) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final existing = _sessions[incoming.sessionId];
    if (existing == null) {
      incoming.createdAtMs ??= now;
      incoming.updatedAtMs = now;
      _sessions[incoming.sessionId] = incoming;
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
    }
    await _persist();
    return _sessions[incoming.sessionId]!;
  }

  Future<void> save(SessionRecord record) async {
    record.updatedAtMs = DateTime.now().millisecondsSinceEpoch;
    _sessions[record.sessionId] = record;
    await _persist();
  }

  /// Hydrates the in-memory index directly without triggering remote writes
  /// (used by subclasses like [SupabaseSessionStore] during startup).
  void putInMemory(SessionRecord record) {
    _sessions[record.sessionId] = record;
  }

  Future<bool> delete(String sessionId) async {
    final removed = _sessions.remove(sessionId);
    if (removed == null) return false;
    await storage.deleteSessionData(sessionId);
    await _persist();
    return true;
  }

  /// Auto-delete sessions, frames, logs, and videos older than [retentionDays].
  /// Uses server-assigned [createdAtMs] (falling back to startedAtMs) so skewed
  /// client clocks cannot bypass retention or prematurely expire sessions.
  Future<int> sweepExpired() async {
    final cutoffMs = DateTime.now()
        .subtract(Duration(days: retentionDays))
        .millisecondsSinceEpoch;
    final expiredIds = _sessions.values
        .where((s) {
          final ts = s.createdAtMs ?? s.startedAtMs;
          return ts > 0 && ts < cutoffMs;
        })
        .map((s) => s.sessionId)
        .toList();
    for (final id in expiredIds) {
      _sessions.remove(id);
      await storage.deleteSessionData(id);
    }
    if (expiredIds.isNotEmpty) {
      await _persist();
    }
    return expiredIds.length;
  }

  File get _remoteConfigFile => File(p.join(dataDir, 'remote_config.json'));

  Future<bool> loadRemoteEnabled({bool fallback = true}) async {
    if (!await _remoteConfigFile.exists()) return fallback;
    try {
      final raw = await _remoteConfigFile.readAsString();
      final json = jsonDecode(raw) as Map<String, dynamic>;
      return (json['enabled'] as bool?) ?? fallback;
    } catch (_) {
      return fallback;
    }
  }

  Future<void> saveRemoteEnabled(bool enabled) async {
    await _remoteConfigFile.writeAsString(
      jsonEncode({'enabled': enabled}),
      flush: true,
    );
  }

  Map<String, dynamic> summaryStats() {
    int localOnly = 0;
    int requested = 0;
    int uploading = 0;
    int ready = 0;
    int totalBytes = 0;
    for (final s in _sessions.values) {
      totalBytes += s.sizeBytes;
      switch (s.status) {
        case SessionStatus.localOnly:
          localOnly++;
        case SessionStatus.requested:
          requested++;
        case SessionStatus.uploading:
        case SessionStatus.stitching:
          uploading++;
        case SessionStatus.ready:
        case SessionStatus.readyFrames:
          ready++;
        case SessionStatus.failed:
        case SessionStatus.expired:
          break;
      }
    }
    return {
      'totalSessions': _sessions.length,
      'localOnly': localOnly,
      'requested': requested,
      'uploading': uploading,
      'ready': ready,
      'totalBytes': totalBytes,
      'retentionDays': retentionDays,
    };
  }

  Future<void> _persist() async {
    if (_saving) {
      _dirty = true;
      return;
    }
    _saving = true;
    try {
      do {
        _dirty = false;
        final payload = jsonEncode(
          _sessions.values.map((s) => s.toJson()).toList(),
        );
        final tmp = File('${_indexFile.path}.tmp');
        final bak = File('${_indexFile.path}.bak');
        await tmp.writeAsString(payload, flush: true);
        if (await _indexFile.exists()) {
          await _indexFile.copy(bak.path);
          await _indexFile.delete();
        }
        await tmp.rename(_indexFile.path);
      } while (_dirty);
    } finally {
      _saving = false;
    }
  }
}
