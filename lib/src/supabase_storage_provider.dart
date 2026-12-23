import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'models.dart';
import 'storage_provider.dart';

/// Cloud [StorageProvider] backed by **Supabase Storage** (REST API).
/// Also keeps a local temp mirror under [tempCacheDir] when stitching with
/// `ffmpeg` or serving HTTP `206` byte-range video streams.
class SupabaseStorageProvider implements StorageProvider {
  SupabaseStorageProvider({
    required String supabaseUrl,
    required this.serviceKey,
    required this.bucket,
    this.tempCacheDir,
    http.Client? client,
  })  : _baseUrl = supabaseUrl.endsWith('/')
            ? supabaseUrl.substring(0, supabaseUrl.length - 1)
            : supabaseUrl,
        _client = client ?? http.Client();

  final String _baseUrl;
  final String serviceKey;
  final String bucket;
  final String? tempCacheDir;
  final http.Client _client;

  static final RegExp _validSegment = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$');

  @override
  String get storageName => 'supabase';

  String get _cacheRoot =>
      tempCacheDir ?? p.join(Directory.systemTemp.path, 'session_replay_cache');

  Map<String, String> _headers({String? contentType, bool upsert = false}) => {
        'apikey': serviceKey,
        'Authorization': 'Bearer $serviceKey',
        if (contentType != null) 'Content-Type': contentType,
        if (upsert) 'x-upsert': 'true',
      };

  String _sanitize(String input) {
    if (!_validSegment.hasMatch(input) || input.contains('..')) {
      throw ArgumentError('Invalid path segment: $input');
    }
    return input;
  }

  String _objectPath(String sessionId, String relativePath) {
    return '${_sanitize(sessionId)}/$relativePath';
  }

  Uri _objectUri(String objectPath) =>
      Uri.parse('$_baseUrl/storage/v1/object/$bucket/$objectPath');

  @override
  Future<void> init() async {
    await Directory(_cacheRoot).create(recursive: true);
    // Ensure private bucket exists (ignore 409 already exists).
    try {
      await _client
          .post(
            Uri.parse('$_baseUrl/storage/v1/bucket'),
            headers: _headers(contentType: 'application/json'),
            body: jsonEncode({'id': bucket, 'name': bucket, 'public': false}),
          )
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  Future<void> _putObject(
    String objectPath,
    Uint8List bytes,
    String contentType,
  ) async {
    final res = await _client
        .post(
          _objectUri(objectPath),
          headers: _headers(contentType: contentType, upsert: true),
          body: bytes,
        )
        .timeout(const Duration(seconds: 30));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw HttpException(
        'Supabase upload failed (${res.statusCode}): ${res.body}',
      );
    }
  }

  Future<Uint8List?> _getObject(String objectPath) async {
    final res = await _client
        .get(_objectUri(objectPath), headers: _headers())
        .timeout(const Duration(seconds: 30));
    if (res.statusCode == 404 || res.statusCode == 400) return null;
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw HttpException(
        'Supabase download failed (${res.statusCode}): ${res.body}',
      );
    }
    return res.bodyBytes;
  }

  Future<List<Map<String, dynamic>>> _listPrefix(String prefix) async {
    final res = await _client
        .post(
          Uri.parse('$_baseUrl/storage/v1/object/list/$bucket'),
          headers: _headers(contentType: 'application/json'),
          body: jsonEncode({
            'prefix': prefix,
            'limit': 1000,
            'sortBy': {'column': 'name', 'order': 'asc'},
          }),
        )
        .timeout(const Duration(seconds: 15));
    if (res.statusCode < 200 || res.statusCode >= 300) return const [];
    final list = jsonDecode(res.body) as List<dynamic>;
    return list.cast<Map<String, dynamic>>();
  }

  @override
  Future<void> writeFrame(
      String sessionId, String fileName, Uint8List bytes) async {
    final safeFile = _sanitize(fileName);
    final contentType = lookupMimeType(safeFile) ?? 'image/jpeg';
    await _putObject(
        _objectPath(sessionId, 'frames/$safeFile'), bytes, contentType);
    // Write-through cache so subsequent dashboard playback & ffmpeg avoid re-downloading.
    final local = File(resolveFramePath(sessionId, safeFile));
    await local.parent.create(recursive: true);
    await local.writeAsBytes(bytes, flush: false);
  }

  @override
  Future<Uint8List?> readFrame(String sessionId, String fileName) async {
    final safeFile = _sanitize(fileName);
    final local = File(resolveFramePath(sessionId, safeFile));
    if (await local.exists()) {
      return local.readAsBytes();
    }
    final bytes = await _getObject(_objectPath(sessionId, 'frames/$safeFile'));
    if (bytes == null) return null;
    await local.parent.create(recursive: true);
    await local.writeAsBytes(bytes, flush: false);
    return bytes;
  }

  @override
  Future<List<String>> listFrameFiles(String sessionId) async {
    final entries = await _listPrefix('${_sanitize(sessionId)}/frames');
    return entries
        .map((e) => e['name'] as String? ?? '')
        .where((name) => name.isNotEmpty)
        .toList()
      ..sort();
  }

  @override
  String resolveFramePath(String sessionId, String fileName) {
    return p.join(
      _cacheRoot,
      _sanitize(sessionId),
      'frames',
      _sanitize(fileName),
    );
  }

  @override
  Future<void> writeManifest(String sessionId, List<FrameEntry> frames) async {
    final content = frames.map((f) => jsonEncode(f.toJson())).join('\n');
    await _putObject(
      _objectPath(sessionId, 'frames.jsonl'),
      Uint8List.fromList(utf8.encode(content)),
      'application/x-ndjson',
    );
  }

  @override
  Future<List<FrameEntry>> readManifest(String sessionId) async {
    final bytes = await _getObject(_objectPath(sessionId, 'frames.jsonl'));
    if (bytes == null) return [];
    final out = <FrameEntry>[];
    for (final line in utf8.decode(bytes).split('\n')) {
      final t = line.trim();
      if (t.isEmpty) continue;
      try {
        out.add(FrameEntry.fromJson(jsonDecode(t) as Map<String, dynamic>));
      } catch (_) {}
    }
    return out;
  }

  @override
  Future<void> writeEvents(String sessionId, List<ReplayEvent> events) async {
    final content = events.map((e) => jsonEncode(e.toJson())).join('\n');
    await _putObject(
      _objectPath(sessionId, 'events.jsonl'),
      Uint8List.fromList(utf8.encode(content)),
      'application/x-ndjson',
    );
  }

  @override
  Future<List<ReplayEvent>> readEvents(String sessionId) async {
    final bytes = await _getObject(_objectPath(sessionId, 'events.jsonl'));
    if (bytes == null) return [];
    final out = <ReplayEvent>[];
    for (final line in utf8.decode(bytes).split('\n')) {
      final t = line.trim();
      if (t.isEmpty) continue;
      try {
        out.add(ReplayEvent.fromJson(jsonDecode(t) as Map<String, dynamic>));
      } catch (_) {}
    }
    return out;
  }

  @override
  String resolveVideoPath(String sessionId, String fileName) {
    return p.join(_cacheRoot, _sanitize(sessionId), _sanitize(fileName));
  }

  @override
  Future<void> saveVideoFile(
      String sessionId, String fileName, File localFile) async {
    final bytes = await localFile.readAsBytes();
    await _putObject(
      _objectPath(sessionId, _sanitize(fileName)),
      bytes,
      'video/mp4',
    );
  }

  @override
  Future<bool> hasVideo(String sessionId, String fileName) async {
    final entries = await _listPrefix(_sanitize(sessionId));
    return entries.any((e) => e['name'] == fileName);
  }

  @override
  Future<File?> openVideoFile(String sessionId, String fileName) async {
    final local = File(resolveVideoPath(sessionId, fileName));
    if (await local.exists()) return local;
    final bytes = await _getObject(_objectPath(sessionId, _sanitize(fileName)));
    if (bytes == null) return null;
    await local.parent.create(recursive: true);
    await local.writeAsBytes(bytes, flush: true);
    return local;
  }

  @override
  Future<int> getSessionDiskUsageBytes(String sessionId) async {
    final safe = _sanitize(sessionId);
    final rootItems = await _listPrefix(safe);
    final frameItems = await _listPrefix('$safe/frames');
    int total = 0;
    for (final item in [...rootItems, ...frameItems]) {
      final meta = item['metadata'];
      if (meta is Map<String, dynamic> && meta['size'] is num) {
        total += (meta['size'] as num).toInt();
      }
    }
    return total;
  }

  @override
  Future<void> deleteSessionData(String sessionId) async {
    final safe = _sanitize(sessionId);
    final frames = await listFrameFiles(safe);
    final rootEntries = await _listPrefix(safe);
    final paths = <String>[
      for (final f in frames) '$safe/frames/$f',
      for (final e in rootEntries)
        if ((e['name'] as String?)?.isNotEmpty == true && e['id'] != null)
          '$safe/${e['name']}',
    ];
    if (paths.isNotEmpty) {
      await _client
          .delete(
            Uri.parse('$_baseUrl/storage/v1/object/$bucket'),
            headers: _headers(contentType: 'application/json'),
            body: jsonEncode({'prefixes': paths}),
          )
          .timeout(const Duration(seconds: 20));
    }
    final localDir = Directory(p.join(_cacheRoot, safe));
    if (await localDir.exists()) {
      await localDir.delete(recursive: true);
    }
  }
}
