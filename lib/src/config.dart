import 'dart:io';

/// Environment-driven configuration for the Session Replay backend.
class ServerConfig {
  ServerConfig({
    required this.port,
    required this.host,
    required this.apiKey,
    this.adminApiKey,
    required this.allowedOrigins,
    required this.dataDir,
    required this.retentionDays,
    required this.cleanupIntervalMinutes,
    required this.maxFrameBytes,
    required this.maxJsonBytes,
    required this.maxConcurrentStitches,
    required this.defaultCaptureIntervalMs,
    required this.defaultPixelRatio,
    required this.defaultQuality,
    required this.defaultMaxStorageMb,
    this.supabaseUrl,
    this.supabaseServiceKey,
    this.supabaseBucket,
  });

  final int port;
  final String host;
  final String apiKey;

  /// Optional admin API key protecting dashboard & destructive endpoints.
  /// If unset in local dev, a loud startup warning is printed.
  final String? adminApiKey;
  final String allowedOrigins;
  final String dataDir;
  final int retentionDays;
  final int cleanupIntervalMinutes;
  final int maxFrameBytes;
  final int maxJsonBytes;
  final int maxConcurrentStitches;

  // Remote config defaults returned to mobile SDKs during polling.
  final int defaultCaptureIntervalMs;
  final double defaultPixelRatio;
  final int defaultQuality;
  final int defaultMaxStorageMb;

  // Optional Supabase Storage & REST DB settings (auto-enabled when set).
  final String? supabaseUrl;
  final String? supabaseServiceKey;
  final String? supabaseBucket;

  bool get useSupabaseStorage =>
      (supabaseUrl?.isNotEmpty ?? false) &&
      (supabaseServiceKey?.isNotEmpty ?? false) &&
      (supabaseBucket?.isNotEmpty ?? false);

  bool get isDefaultApiKey => apiKey == 'dev-replay-key-change-me';

  /// Reads a local `.env` file if present. Real OS environment variables
  /// always take precedence (safe for Docker / Render / Fly.io).
  static Map<String, String> _loadDotEnv() {
    final file = File('.env');
    if (!file.existsSync()) return const {};
    final result = <String, String>{};
    for (final rawLine in file.readAsLinesSync()) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final idx = line.indexOf('=');
      if (idx <= 0) continue;
      final key = line.substring(0, idx).trim();
      var value = line.substring(idx + 1).trim();
      if ((value.startsWith('"') && value.endsWith('"')) ||
          (value.startsWith("'") && value.endsWith("'"))) {
        if (value.length >= 2) {
          value = value.substring(1, value.length - 1);
        }
      }
      result[key] = value;
    }
    return result;
  }

  factory ServerConfig.fromEnv() {
    final env = <String, String>{
      ..._loadDotEnv(),
      ...Platform.environment,
    };
    final adminKey = env['ADMIN_API_KEY']?.trim();
    return ServerConfig(
      port: int.tryParse(env['PORT'] ?? '') ?? 8080,
      host: env['HOST'] ?? '0.0.0.0',
      apiKey: env['REPLAY_API_KEY'] ?? 'dev-replay-key-change-me',
      adminApiKey: (adminKey != null && adminKey.isNotEmpty) ? adminKey : null,
      allowedOrigins: env['ALLOWED_ORIGINS'] ?? '*',
      dataDir: env['DATA_DIR'] ?? 'data',
      retentionDays: int.tryParse(env['RETENTION_DAYS'] ?? '') ?? 7,
      cleanupIntervalMinutes:
          int.tryParse(env['CLEANUP_INTERVAL_MINUTES'] ?? '') ?? 60,
      maxFrameBytes:
          int.tryParse(env['MAX_FRAME_BYTES'] ?? '') ?? 2 * 1024 * 1024, // 2 MB
      maxJsonBytes:
          int.tryParse(env['MAX_JSON_BYTES'] ?? '') ?? 10 * 1024 * 1024, // 10 MB
      maxConcurrentStitches:
          int.tryParse(env['MAX_CONCURRENT_STITCHES'] ?? '') ?? 2,
      defaultCaptureIntervalMs:
          int.tryParse(env['SDK_CAPTURE_INTERVAL_MS'] ?? '') ?? 1000,
      defaultPixelRatio:
          double.tryParse(env['SDK_PIXEL_RATIO'] ?? '') ?? 0.4,
      defaultQuality: int.tryParse(env['SDK_QUALITY'] ?? '') ?? 60,
      defaultMaxStorageMb: int.tryParse(env['SDK_MAX_STORAGE_MB'] ?? '') ?? 100,
      supabaseUrl: env['SUPABASE_URL'],
      supabaseServiceKey: env['SUPABASE_SERVICE_KEY'],
      supabaseBucket: env['SUPABASE_BUCKET'] ?? 'session-replays',
    );
  }
}
