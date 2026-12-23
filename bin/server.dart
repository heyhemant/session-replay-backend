import 'dart:io';
import 'package:session_replay_backend/src/config.dart';
import 'package:session_replay_backend/src/server.dart';
import 'package:session_replay_backend/src/session_store.dart';
import 'package:session_replay_backend/src/storage_provider.dart';
import 'package:session_replay_backend/src/video_stitcher.dart';

Future<void> main() async {
  final config = ServerConfig.fromEnv();
  final storage = LocalDiskStorageProvider(rootDir: config.dataDir);
  final store = SessionStore(
    dataDir: config.dataDir,
    storage: storage,
    retentionDays: config.retentionDays,
  );
  final stitcher = VideoStitcher(
    storage: storage,
    maxConcurrent: config.maxConcurrentStitches,
  );
  final server = ReplayServer(
    config: config,
    storage: storage,
    store: store,
    stitcher: stitcher,
  );

  await server.start();

  ProcessSignal.sigint.watch().listen((_) async {
    await server.stop();
    exit(0);
  });
}
