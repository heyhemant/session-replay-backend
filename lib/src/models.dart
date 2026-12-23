/// Lifecycle state of a recorded mobile session.
enum SessionStatus {
  /// Recorded on the mobile device; only metadata has been synced to the server.
  localOnly('LOCAL_ONLY'),

  /// Admin clicked "Request Replay"; waiting for device (silent push or next open).
  requested('REQUESTED'),

  /// Device is actively uploading compressed frames and logs.
  uploading('UPLOADING'),

  /// Frames are uploaded; server worker is stitching an MP4 via ffmpeg.
  stitching('STITCHING'),

  /// MP4 video is ready for playback & download.
  ready('READY'),

  /// Frames & logs are uploaded and playable in the interactive dashboard player
  /// (used when ffmpeg is not installed or video stitching is skipped).
  readyFrames('READY_FRAMES'),

  /// Stitching or upload encountered an error.
  failed('FAILED'),

  /// Session exceeded the 7-day retention policy.
  expired('EXPIRED');

  const SessionStatus(this.value);
  final String value;

  static SessionStatus fromValue(String? raw) {
    for (final s in values) {
      if (s.value == raw) return s;
    }
    return SessionStatus.localOnly;
  }
}

class FrameEntry {
  FrameEntry({
    required this.fileName,
    required this.offsetMs,
    required this.durationMs,
    required this.wallClockMs,
    this.route,
    this.width,
    this.height,
    this.sizeBytes,
  });

  final String fileName;
  final int offsetMs;
  final int durationMs;
  final int wallClockMs;
  final String? route;
  final int? width;
  final int? height;
  final int? sizeBytes;

  Map<String, dynamic> toJson() => {
        'fileName': fileName,
        'offsetMs': offsetMs,
        'durationMs': durationMs,
        'wallClockMs': wallClockMs,
        if (route != null) 'route': route,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
        if (sizeBytes != null) 'sizeBytes': sizeBytes,
      };

  factory FrameEntry.fromJson(Map<String, dynamic> json) => FrameEntry(
        fileName: json['fileName'] as String,
        offsetMs: (json['offsetMs'] as num?)?.toInt() ?? 0,
        durationMs: (json['durationMs'] as num?)?.toInt() ?? 1000,
        wallClockMs: (json['wallClockMs'] as num?)?.toInt() ?? 0,
        route: json['route'] as String?,
        width: (json['width'] as num?)?.toInt(),
        height: (json['height'] as num?)?.toInt(),
        sizeBytes: (json['sizeBytes'] as num?)?.toInt(),
      );
}

class ReplayEvent {
  ReplayEvent({
    required this.type,
    required this.offsetMs,
    required this.wallClockMs,
    required this.message,
    this.level,
    this.route,
    this.x,
    this.y,
    this.meta,
  });

  final String type; // 'log' | 'route' | 'tap' | 'lifecycle' | 'error'
  final int offsetMs;
  final int wallClockMs;
  final String message;
  final String? level; // 'info' | 'warn' | 'error'
  final String? route;
  final double? x;
  final double? y;
  final Map<String, dynamic>? meta;

  Map<String, dynamic> toJson() => {
        'type': type,
        'offsetMs': offsetMs,
        'wallClockMs': wallClockMs,
        'message': message,
        if (level != null) 'level': level,
        if (route != null) 'route': route,
        if (x != null) 'x': x,
        if (y != null) 'y': y,
        if (meta != null) 'meta': meta,
      };

  factory ReplayEvent.fromJson(Map<String, dynamic> json) => ReplayEvent(
        type: (json['type'] as String?) ?? 'log',
        offsetMs: (json['offsetMs'] as num?)?.toInt() ?? 0,
        wallClockMs: (json['wallClockMs'] as num?)?.toInt() ?? 0,
        message: (json['message'] as String?) ?? '',
        level: json['level'] as String?,
        route: json['route'] as String?,
        x: (json['x'] as num?)?.toDouble(),
        y: (json['y'] as num?)?.toDouble(),
        meta: json['meta'] is Map<String, dynamic>
            ? json['meta'] as Map<String, dynamic>
            : null,
      );
}

class SessionRecord {
  SessionRecord({
    required this.sessionId,
    required this.deviceId,
    this.userId,
    this.platform,
    this.appVersion,
    this.osVersion,
    required this.startedAtMs,
    this.endedAtMs,
    required this.durationMs,
    required this.frameCount,
    this.uploadedFrameCount = 0,
    required this.sizeBytes,
    required this.status,
    this.requestedAtMs,
    this.videoReady = false,
    this.videoFileName,
    this.errorMessage,
    this.createdAtMs,
    this.updatedAtMs,
    this.pushToken,
    List<String>? routes,
  }) : routes = routes ?? [];

  final String sessionId;
  final String deviceId;
  String? userId;
  String? platform;
  String? appVersion;
  String? osVersion;
  int startedAtMs;
  int? endedAtMs;
  int durationMs;
  int frameCount;
  int uploadedFrameCount;
  int sizeBytes;
  SessionStatus status;
  int? requestedAtMs;
  bool videoReady;
  String? videoFileName;
  String? errorMessage;

  /// Server-assigned ingestion timestamp used for retention sweeps
  /// (protects against skewed or tampered client device clocks).
  int? createdAtMs;
  int? updatedAtMs;
  String? pushToken;
  List<String> routes;

  Map<String, dynamic> toJson() => {
        'sessionId': sessionId,
        'deviceId': deviceId,
        'userId': userId,
        'platform': platform,
        'appVersion': appVersion,
        'osVersion': osVersion,
        'startedAtMs': startedAtMs,
        'endedAtMs': endedAtMs,
        'durationMs': durationMs,
        'frameCount': frameCount,
        'uploadedFrameCount': uploadedFrameCount,
        'sizeBytes': sizeBytes,
        'status': status.value,
        'requestedAtMs': requestedAtMs,
        'videoReady': videoReady,
        'videoFileName': videoFileName,
        'errorMessage': errorMessage,
        'createdAtMs': createdAtMs ?? DateTime.now().millisecondsSinceEpoch,
        'updatedAtMs': updatedAtMs ?? DateTime.now().millisecondsSinceEpoch,
        'pushToken': pushToken,
        'routes': routes,
      };

  factory SessionRecord.fromJson(Map<String, dynamic> json) => SessionRecord(
        sessionId: json['sessionId'] as String,
        deviceId: (json['deviceId'] as String?) ?? 'unknown',
        userId: json['userId'] as String?,
        platform: json['platform'] as String?,
        appVersion: json['appVersion'] as String?,
        osVersion: json['osVersion'] as String?,
        startedAtMs: (json['startedAtMs'] as num?)?.toInt() ?? 0,
        endedAtMs: (json['endedAtMs'] as num?)?.toInt(),
        durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
        frameCount: (json['frameCount'] as num?)?.toInt() ?? 0,
        uploadedFrameCount:
            (json['uploadedFrameCount'] as num?)?.toInt() ?? 0,
        sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
        status: SessionStatus.fromValue(json['status'] as String?),
        requestedAtMs: (json['requestedAtMs'] as num?)?.toInt(),
        videoReady: (json['videoReady'] as bool?) ?? false,
        videoFileName: json['videoFileName'] as String?,
        errorMessage: json['errorMessage'] as String?,
        createdAtMs: (json['createdAtMs'] as num?)?.toInt(),
        updatedAtMs: (json['updatedAtMs'] as num?)?.toInt(),
        pushToken: json['pushToken'] as String?,
        routes: (json['routes'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList() ??
            [],
      );
}

class RemoteConfig {
  const RemoteConfig({
    required this.enabled,
    required this.captureIntervalMs,
    required this.pixelRatio,
    required this.quality,
    required this.maxStorageMb,
    required this.retentionDays,
  });

  final bool enabled;
  final int captureIntervalMs;
  final double pixelRatio;
  final int quality;
  final int maxStorageMb;
  final int retentionDays;

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'captureIntervalMs': captureIntervalMs,
        'pixelRatio': pixelRatio,
        'quality': quality,
        'maxStorageMb': maxStorageMb,
        'retentionDays': retentionDays,
      };
}
