import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'models.dart';

/// Abstraction over frame/log/video object storage.
/// Swap [LocalDiskStorageProvider] for a Supabase Storage / S3 implementation
/// without touching any route handler or stitcher code.
abstract class StorageProvider {
  String get storageName;
  Future<void> init();

  Future<void> writeFrame(String sessionId, String fileName, Uint8List bytes);
  Future<Uint8List?> readFrame(String sessionId, String fileName);
  Future<List<String>> listFrameFiles(String sessionId);
  String resolveFramePath(String sessionId, String fileName);

  Future<void> writeManifest(String sessionId, List<FrameEntry> frames);
  Future<List<FrameEntry>> readManifest(String sessionId);

  Future<void> writeEvents(String sessionId, List<ReplayEvent> events);
  Future<List<ReplayEvent>> readEvents(String sessionId);

  String resolveVideoPath(String sessionId, String fileName);
  Future<void> saveVideoFile(String sessionId, String fileName, File localFile);
  Future<bool> hasVideo(String sessionId, String fileName);
  Future<File?> openVideoFile(String sessionId, String fileName);

  Future<int> getSessionDiskUsageBytes(String sessionId);
  Future<void> deleteSessionData(String sessionId);
}

class LocalDiskStorageProvider implements StorageProvider {
  LocalDiskStorageProvider({required this.rootDir});

  final String rootDir;

  @override
  String get storageName => 'local_disk';

  String get _sessionsDir => p.join(rootDir, 'sessions');

  String _sessionDir(String sessionId) {
    final safe = _sanitizeSegment(sessionId);
    return p.join(_sessionsDir, safe);
  }

  String _framesDir(String sessionId) => p.join(_sessionDir(sessionId), 'frames');

  static final RegExp _validSegment = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$');

  String _sanitizeSegment(String input) {
    if (!_validSegment.hasMatch(input) || input.contains('..')) {
      throw ArgumentError('Invalid path segment: $input');
    }
    return input;
  }

  @override
  Future<void> init() async {
    await Directory(_sessionsDir).create(recursive: true);
  }

  @override
  Future<void> writeFrame(
      String sessionId, String fileName, Uint8List bytes) async {
    final safeFile = _sanitizeSegment(fileName);
    final dir = Directory(_framesDir(sessionId));
    await dir.create(recursive: true);
    final file = File(p.join(dir.path, safeFile));
    await file.writeAsBytes(bytes, flush: true);
  }

  @override
  Future<Uint8List?> readFrame(String sessionId, String fileName) async {
    final file = File(resolveFramePath(sessionId, fileName));
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  @override
  Future<List<String>> listFrameFiles(String sessionId) async {
    final dir = Directory(_framesDir(sessionId));
    if (!await dir.exists()) return [];
    final files = await dir
        .list()
        .where((e) => e is File)
        .map((e) => p.basename(e.path))
        .toList();
    files.sort();
    return files;
  }

  @override
  String resolveFramePath(String sessionId, String fileName) {
    return p.join(_framesDir(sessionId), _sanitizeSegment(fileName));
  }

  @override
  Future<void> writeManifest(String sessionId, List<FrameEntry> frames) async {
    final dir = Directory(_sessionDir(sessionId));
    await dir.create(recursive: true);
    final file = File(p.join(dir.path, 'frames.jsonl'));
    final sink = file.openWrite();
    for (final f in frames) {
      sink.writeln(jsonEncode(f.toJson()));
    }
    await sink.flush();
    await sink.close();
  }

  @override
  Future<List<FrameEntry>> readManifest(String sessionId) async {
    final file = File(p.join(_sessionDir(sessionId), 'frames.jsonl'));
    if (!await file.exists()) return [];
    final lines = await file.readAsLines();
    final result = <FrameEntry>[];
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      try {
        result.add(FrameEntry.fromJson(
            jsonDecode(trimmed) as Map<String, dynamic>));
      } catch (_) {}
    }
    return result;
  }

  @override
  Future<void> writeEvents(String sessionId, List<ReplayEvent> events) async {
    final dir = Directory(_sessionDir(sessionId));
    await dir.create(recursive: true);
    final file = File(p.join(dir.path, 'events.jsonl'));
    final sink = file.openWrite();
    for (final e in events) {
      sink.writeln(jsonEncode(e.toJson()));
    }
    await sink.flush();
    await sink.close();
  }

  @override
  Future<List<ReplayEvent>> readEvents(String sessionId) async {
    final file = File(p.join(_sessionDir(sessionId), 'events.jsonl'));
    if (!await file.exists()) return [];
    final lines = await file.readAsLines();
    final result = <ReplayEvent>[];
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      try {
        result.add(ReplayEvent.fromJson(
            jsonDecode(trimmed) as Map<String, dynamic>));
      } catch (_) {}
    }
    return result;
  }

  @override
  String resolveVideoPath(String sessionId, String fileName) {
    return p.join(_sessionDir(sessionId), _sanitizeSegment(fileName));
  }

  @override
  Future<void> saveVideoFile(
      String sessionId, String fileName, File localFile) async {
    final target = resolveVideoPath(sessionId, fileName);
    if (p.equals(p.normalize(localFile.path), p.normalize(target))) return;
    await localFile.copy(target);
  }

  @override
  Future<bool> hasVideo(String sessionId, String fileName) async {
    return File(resolveVideoPath(sessionId, fileName)).exists();
  }

  @override
  Future<File?> openVideoFile(String sessionId, String fileName) async {
    final file = File(resolveVideoPath(sessionId, fileName));
    if (!await file.exists()) return null;
    return file;
  }

  @override
  Future<int> getSessionDiskUsageBytes(String sessionId) async {
    final dir = Directory(_sessionDir(sessionId));
    if (!await dir.exists()) return 0;
    int total = 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        total += await entity.length();
      }
    }
    return total;
  }

  @override
  Future<void> deleteSessionData(String sessionId) async {
    final dir = Directory(_sessionDir(sessionId));
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }
}
