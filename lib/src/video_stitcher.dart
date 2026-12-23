import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'models.dart';
import 'storage_provider.dart';

class StitchResult {
  const StitchResult({
    required this.success,
    required this.usedFfmpeg,
    this.videoFileName,
    this.message,
  });

  final bool success;
  final bool usedFfmpeg;
  final String? videoFileName;
  final String? message;
}

/// Stitches variable-duration frame sequences into browser-playable H.264 MP4s
/// using ffmpeg's concat demuxer with bounded concurrency and timeout safety.
class VideoStitcher {
  VideoStitcher({
    required this.storage,
    this.maxConcurrent = 2,
    this.timeout = const Duration(minutes: 2),
  });

  final StorageProvider storage;
  final int maxConcurrent;
  final Duration timeout;

  bool? _ffmpegAvailable;
  int _activeJobs = 0;
  final Queue<Completer<void>> _waitQueue = Queue<Completer<void>>();

  Future<bool> isFfmpegAvailable() async {
    if (_ffmpegAvailable != null) return _ffmpegAvailable!;
    try {
      final res = await Process.run('ffmpeg', ['-version']);
      _ffmpegAvailable = res.exitCode == 0;
    } catch (_) {
      _ffmpegAvailable = false;
    }
    return _ffmpegAvailable!;
  }

  Future<void> _acquireSlot() async {
    if (_activeJobs < maxConcurrent) {
      _activeJobs++;
      return;
    }
    final completer = Completer<void>();
    _waitQueue.add(completer);
    await completer.future;
  }

  void _releaseSlot() {
    if (_waitQueue.isNotEmpty) {
      _waitQueue.removeFirst().complete();
    } else {
      _activeJobs--;
    }
  }

  String _escapeConcatPath(String fullPath) {
    return fullPath.replaceAll('\\', '/').replaceAll("'", "'\\''");
  }

  Future<StitchResult> stitchSession(String sessionId) async {
    await _acquireSlot();
    try {
      return await _stitchSessionLocked(sessionId);
    } finally {
      _releaseSlot();
    }
  }

  Future<StitchResult> _stitchSessionLocked(String sessionId) async {
    final frames = await storage.readManifest(sessionId);
    final frameFiles = frames.isNotEmpty
        ? frames
        : (await storage.listFrameFiles(sessionId))
            .map((f) => FrameEntry(
                  fileName: f,
                  offsetMs: 0,
                  durationMs: 1000,
                  wallClockMs: 0,
                ))
            .toList();

    if (frameFiles.isEmpty) {
      return const StitchResult(
        success: false,
        usedFfmpeg: false,
        message: 'No frames uploaded for this session.',
      );
    }

    if (!await isFfmpegAvailable()) {
      return const StitchResult(
        success: true,
        usedFfmpeg: false,
        message:
            'ffmpeg not found on PATH. Frames are ready in the interactive frame-stream replay player.',
      );
    }

    const videoFileName = 'replay.mp4';
    final outputPath = storage.resolveVideoPath(sessionId, videoFileName);
    final concatListPath = p.join(p.dirname(outputPath), 'concat.txt');
    final concatFile = File(concatListPath);

    try {
      final buf = StringBuffer();
      String? lastValidPath;
      for (final f in frameFiles) {
        final fullPath = storage.resolveFramePath(sessionId, f.fileName);
        final localFile = File(fullPath);
        if (!await localFile.exists()) {
          final remoteBytes = await storage.readFrame(sessionId, f.fileName);
          if (remoteBytes == null) continue;
          await localFile.parent.create(recursive: true);
          await localFile.writeAsBytes(remoteBytes, flush: false);
        }
        final escaped = _escapeConcatPath(fullPath);
        final sec = (f.durationMs.clamp(100, 30000) / 1000.0)
            .toStringAsFixed(3);
        buf.writeln("file '$escaped'");
        buf.writeln('duration $sec');
        lastValidPath = escaped;
      }

      if (lastValidPath == null) {
        return const StitchResult(
          success: false,
          usedFfmpeg: true,
          message: 'Manifest referenced frames that do not exist on storage.',
        );
      }
      // Repeat last valid frame per ffmpeg concat demuxer requirement.
      buf.writeln("file '$lastValidPath'");
      await concatFile.writeAsString(buf.toString(), flush: true);

      final process = await Process.start('ffmpeg', [
        '-y',
        '-f',
        'concat',
        '-safe',
        '0',
        '-i',
        concatListPath,
        '-vsync',
        'vfr',
        '-vf',
        'pad=ceil(iw/2)*2:ceil(ih/2)*2',
        '-c:v',
        'libx264',
        '-pix_fmt',
        'yuv420p',
        '-movflags',
        '+faststart',
        outputPath,
      ]);

      final stderrBuf = StringBuffer();
      final stderrSub = process.stderr
          .transform(const SystemEncoding().decoder)
          .listen(stderrBuf.write);
      final stdoutSub = process.stdout.listen((_) {});

      int exitCode;
      try {
        exitCode = await process.exitCode.timeout(timeout);
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        return StitchResult(
          success: false,
          usedFfmpeg: true,
          message: 'ffmpeg timed out after ${timeout.inSeconds}s.',
        );
      } finally {
        await stderrSub.cancel();
        await stdoutSub.cancel();
      }

      if (exitCode != 0) {
        return StitchResult(
          success: false,
          usedFfmpeg: true,
          message: 'ffmpeg failed (exit $exitCode): $stderrBuf',
        );
      }

      await storage.saveVideoFile(sessionId, videoFileName, File(outputPath));

      return const StitchResult(
        success: true,
        usedFfmpeg: true,
        videoFileName: videoFileName,
      );
    } finally {
      if (await concatFile.exists()) {
        await concatFile.delete();
      }
    }
  }
}
