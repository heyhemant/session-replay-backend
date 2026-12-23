import 'dart:convert';
import 'dart:typed_data';
import 'package:session_replay_backend/src/config.dart';
import 'package:session_replay_backend/src/models.dart';
import 'package:session_replay_backend/src/session_store.dart';
import 'package:session_replay_backend/src/storage_provider.dart';

/// Seeds realistic demo sessions (including one READY_FRAMES session with SVG frames
/// showing a masked payment card, tap events, route transitions, and logs).
Future<void> main() async {
  final config = ServerConfig.fromEnv();
  final storage = LocalDiskStorageProvider(rootDir: config.dataDir);
  final store = SessionStore(
    dataDir: config.dataDir,
    storage: storage,
    retentionDays: config.retentionDays,
  );
  await store.init();

  final now = DateTime.now().millisecondsSinceEpoch;

  // 1) A LOCAL_ONLY session (admin can click "Request Replay" on this one)
  await store.upsert(SessionRecord(
    sessionId: 'sess_local_9042',
    deviceId: 'android_pixel8_4f2a',
    userId: 'usr_ananya_19',
    platform: 'android',
    appVersion: '2.4.1',
    osVersion: 'Android 15',
    startedAtMs: now - 1000 * 60 * 18,
    endedAtMs: now - 1000 * 60 * 14,
    durationMs: 240000,
    frameCount: 142,
    sizeBytes: 3840000,
    status: SessionStatus.localOnly,
    routes: ['/home', '/products', '/cart', '/checkout'],
  ));

  // 2) A REQUESTED session waiting for device foreground poll / silent push
  await store.upsert(SessionRecord(
    sessionId: 'sess_req_3187',
    deviceId: 'ios_iphone15_9c1b',
    userId: 'usr_rohit_82',
    platform: 'ios',
    appVersion: '2.4.1',
    osVersion: 'iOS 18.2',
    startedAtMs: now - 1000 * 60 * 65,
    endedAtMs: now - 1000 * 60 * 58,
    durationMs: 420000,
    frameCount: 215,
    sizeBytes: 5120000,
    status: SessionStatus.requested,
    requestedAtMs: now - 1000 * 60 * 5,
    pushToken: 'apns_mock_token_9c1b',
    routes: ['/home', '/profile', '/settings'],
  ));

  // 3) A READY_FRAMES demo session with playable visual frames + synced logs
  const demoId = 'sess_demo_checkout_7710';
  final startMs = now - 1000 * 60 * 42;
  final screens = [
    _DemoScreen(
      file: 'frame_0001.svg',
      offsetMs: 0,
      durationMs: 1400,
      route: '/home',
      title: 'Home Feed',
      subtitle: 'Welcome back, Hemant',
      accent: '#6366f1',
      buttonLabel: 'Browse Electronics',
      tapX: 0.5,
      tapY: 0.72,
      masked: false,
    ),
    _DemoScreen(
      file: 'frame_0002.svg',
      offsetMs: 1400,
      durationMs: 1600,
      route: '/products',
      title: 'Wireless Headphones Pro',
      subtitle: '₹12,999 · In stock',
      accent: '#0ea5e9',
      buttonLabel: 'Add to Cart',
      tapX: 0.5,
      tapY: 0.74,
      masked: false,
    ),
    _DemoScreen(
      file: 'frame_0003.svg',
      offsetMs: 3000,
      durationMs: 1800,
      route: '/cart',
      title: 'Your Cart (1 item)',
      subtitle: 'Total: ₹12,999',
      accent: '#10b981',
      buttonLabel: 'Proceed to Checkout',
      tapX: 0.5,
      tapY: 0.76,
      masked: false,
    ),
    _DemoScreen(
      file: 'frame_0004.svg',
      offsetMs: 4800,
      durationMs: 2200,
      route: '/checkout',
      title: 'Secure Payment',
      subtitle: 'Card & CVV automatically redacted',
      accent: '#f59e0b',
      buttonLabel: 'Pay ₹12,999',
      tapX: 0.5,
      tapY: 0.78,
      masked: true,
    ),
    _DemoScreen(
      file: 'frame_0005.svg',
      offsetMs: 7000,
      durationMs: 2000,
      route: '/checkout',
      title: 'Payment Error (502)',
      subtitle: 'Gateway timeout — retry available',
      accent: '#ef4444',
      buttonLabel: 'Retry Payment',
      tapX: 0.5,
      tapY: 0.78,
      masked: true,
    ),
  ];

  final manifest = <FrameEntry>[];
  for (final s in screens) {
    final svg = _buildPhoneSvg(s);
    final bytes = Uint8List.fromList(utf8.encode(svg));
    await storage.writeFrame(demoId, s.file, bytes);
    manifest.add(FrameEntry(
      fileName: s.file,
      offsetMs: s.offsetMs,
      durationMs: s.durationMs,
      wallClockMs: startMs + s.offsetMs,
      route: s.route,
      width: 360,
      height: 640,
      sizeBytes: bytes.length,
    ));
  }
  await storage.writeManifest(demoId, manifest);

  final events = [
    ReplayEvent(type: 'lifecycle', offsetMs: 0, wallClockMs: startMs, message: 'Session started (v2.4.1, Android 15)'),
    ReplayEvent(type: 'route', offsetMs: 50, wallClockMs: startMs + 50, message: 'Navigated to /home', route: '/home'),
    ReplayEvent(type: 'tap', offsetMs: 1200, wallClockMs: startMs + 1200, message: 'Tap "Browse Electronics"', route: '/home', x: 0.5, y: 0.72),
    ReplayEvent(type: 'route', offsetMs: 1400, wallClockMs: startMs + 1400, message: 'Navigated to /products', route: '/products'),
    ReplayEvent(type: 'log', offsetMs: 1850, wallClockMs: startMs + 1850, level: 'info', message: 'Product SKU-884 loaded in 142ms', route: '/products'),
    ReplayEvent(type: 'tap', offsetMs: 2800, wallClockMs: startMs + 2800, message: 'Tap "Add to Cart"', route: '/products', x: 0.5, y: 0.74),
    ReplayEvent(type: 'route', offsetMs: 3000, wallClockMs: startMs + 3000, message: 'Navigated to /cart', route: '/cart'),
    ReplayEvent(type: 'tap', offsetMs: 4600, wallClockMs: startMs + 4600, message: 'Tap "Proceed to Checkout"', route: '/cart', x: 0.5, y: 0.76),
    ReplayEvent(type: 'route', offsetMs: 4800, wallClockMs: startMs + 4800, message: 'Navigated to /checkout', route: '/checkout'),
    ReplayEvent(type: 'log', offsetMs: 5200, wallClockMs: startMs + 5200, level: 'info', message: 'ReplayMask active on card_number & cvv fields', route: '/checkout'),
    ReplayEvent(type: 'tap', offsetMs: 6700, wallClockMs: startMs + 6700, message: 'Tap "Pay ₹12,999"', route: '/checkout', x: 0.5, y: 0.78),
    ReplayEvent(type: 'error', offsetMs: 7050, wallClockMs: startMs + 7050, level: 'error', message: 'POST /payments returned HTTP 502 Bad Gateway', route: '/checkout'),
  ];
  await storage.writeEvents(demoId, events);

  final diskBytes = await storage.getSessionDiskUsageBytes(demoId);
  await store.save(SessionRecord(
    sessionId: demoId,
    deviceId: 'android_s24_7710',
    userId: 'usr_hemant_01',
    platform: 'android',
    appVersion: '2.4.1',
    osVersion: 'Android 15',
    startedAtMs: startMs,
    endedAtMs: startMs + 9000,
    durationMs: 9000,
    frameCount: manifest.length,
    uploadedFrameCount: manifest.length,
    sizeBytes: diskBytes,
    status: SessionStatus.readyFrames,
    videoReady: false,
    errorMessage: 'Demo frames ready (install ffmpeg for MP4 export).',
    routes: ['/home', '/products', '/cart', '/checkout'],
  ));

  print('Seeded 3 demo sessions into ${config.dataDir}/');
}

class _DemoScreen {
  const _DemoScreen({
    required this.file,
    required this.offsetMs,
    required this.durationMs,
    required this.route,
    required this.title,
    required this.subtitle,
    required this.accent,
    required this.buttonLabel,
    required this.tapX,
    required this.tapY,
    required this.masked,
  });

  final String file;
  final int offsetMs;
  final int durationMs;
  final String route;
  final String title;
  final String subtitle;
  final String accent;
  final String buttonLabel;
  final double tapX;
  final double tapY;
  final bool masked;
}

String _buildPhoneSvg(_DemoScreen s) {
  final maskBlock = s.masked
      ? '''
  <rect x="28" y="250" width="304" height="120" rx="14" fill="#18181b" stroke="#3f3f46" stroke-dasharray="6 4"/>
  <rect x="44" y="274" width="210" height="22" rx="6" fill="#09090b"/>
  <text x="149" y="290" fill="#a1a1aa" font-size="11" font-family="monospace" text-anchor="middle">REDACTED BY ReplayMask</text>
  <rect x="44" y="312" width="110" height="22" rx="6" fill="#09090b"/>
  <text x="99" y="327" fill="#a1a1aa" font-size="11" font-family="monospace" text-anchor="middle">CVV MASKED</text>
  <rect x="168" y="312" width="144" height="22" rx="6" fill="#09090b"/>
  <text x="240" y="327" fill="#a1a1aa" font-size="11" font-family="monospace" text-anchor="middle">EXP MASKED</text>
'''
      : '''
  <rect x="28" y="250" width="304" height="130" rx="16" fill="#1e293b"/>
  <rect x="44" y="272" width="160" height="16" rx="8" fill="#334155"/>
  <rect x="44" y="300" width="240" height="12" rx="6" fill="#334155"/>
  <rect x="44" y="324" width="190" height="12" rx="6" fill="#334155"/>
  <rect x="44" y="348" width="100" height="18" rx="9" fill="${s.accent}" opacity="0.3"/>
''';

  final cx = (s.tapX * 360).round();
  final cy = (s.tapY * 640).round();

  return '''<svg xmlns="http://www.w3.org/2000/svg" width="360" height="640" viewBox="0 0 360 640">
  <rect width="360" height="640" fill="#0f172a"/>
  <rect x="0" y="0" width="360" height="36" fill="#020617"/>
  <text x="20" y="23" fill="#94a3b8" font-size="12" font-family="sans-serif">14:32</text>
  <text x="340" y="23" fill="#94a3b8" font-size="12" font-family="sans-serif" text-anchor="end">5G · 92%</text>
  <rect x="20" y="56" width="320" height="44" rx="12" fill="#1e293b"/>
  <text x="36" y="83" fill="${s.accent}" font-size="13" font-family="monospace">${s.route}</text>
  <text x="28" y="155" fill="#f8fafc" font-size="24" font-weight="700" font-family="sans-serif">${s.title}</text>
  <text x="28" y="186" fill="#94a3b8" font-size="14" font-family="sans-serif">${s.subtitle}</text>
  <rect x="28" y="210" width="304" height="4" rx="2" fill="${s.accent}"/>
  $maskBlock
  <rect x="28" y="454" width="304" height="52" rx="14" fill="${s.accent}"/>
  <text x="180" y="486" fill="#ffffff" font-size="15" font-weight="600" font-family="sans-serif" text-anchor="middle">${s.buttonLabel}</text>
  <circle cx="$cx" cy="$cy" r="22" fill="${s.accent}" opacity="0.25"/>
  <circle cx="$cx" cy="$cy" r="7" fill="#ffffff" opacity="0.85"/>
  <text x="180" y="608" fill="#475569" font-size="11" font-family="monospace" text-anchor="middle">frame ${s.file} · +${s.offsetMs}ms</text>
</svg>''';
}
