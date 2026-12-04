import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Small FFmpeg helpers used by the editor UI: thumbnails, audio waveforms
/// and duration lookups. Everything runs on-device with FFmpegKit.
class FfmpegService {
  FfmpegService._();

  static Future<Directory> get _cacheDir async {
    final dir = await getTemporaryDirectory();
    final thumbs = Directory(p.join(dir.path, 'edivison_thumbs'));
    if (!await thumbs.exists()) await thumbs.create(recursive: true);
    return thumbs;
  }

  static String _quote(String path) => "'${path.replaceAll("'", "'\\''")}'";

  /// Extracts one frame from [videoPath] at [atMs] and saves it as a JPEG.
  /// Returns the thumbnail file path, or null if FFmpeg failed.
  static Future<String?> makeThumbnail(String videoPath, int atMs) async {
    final dir = await _cacheDir;
    final out = p.join(
      dir.path,
      '${videoPath.hashCode}_$atMs.jpg',
    );
    if (await File(out).exists()) return out;
    final seconds = (atMs / 1000).toStringAsFixed(3);
    final session = await FFmpegKit.execute(
      '-y -ss $seconds -i ${_quote(videoPath)} -frames:v 1 '
      '-q:v 4 ${_quote(out)}',
    );
    final rc = await session.getReturnCode();
    if (ReturnCode.isSuccess(rc) && await File(out).exists()) return out;
    return null;
  }

  /// Renders a real audio waveform image for [videoPath] with FFmpeg's
  /// showwavespic filter. Returns the PNG path, or null on failure.
  static Future<String?> makeWaveform(String videoPath) async {
    final dir = await _cacheDir;
    final out = p.join(dir.path, '${videoPath.hashCode}_wave.png');
    if (await File(out).exists()) return out;
    final session = await FFmpegKit.execute(
      '-y -i ${_quote(videoPath)} '
      '-filter_complex "[0:a]showwavespic=s=1200x160:colors=#9C7B54" '
      '-frames:v 1 ${_quote(out)}',
    );
    final rc = await session.getReturnCode();
    if (ReturnCode.isSuccess(rc) && await File(out).exists()) return out;
    return null;
  }

  /// Duration of a media file in milliseconds, via FFprobe.
  static Future<int?> getDurationMs(String mediaPath) async {
    final session = await FFprobeKit.getMediaInformation(mediaPath);
    final info = session.getMediaInformation();
    final duration = info?.getDuration();
    if (duration == null) return null;
    return (double.parse(duration) * 1000).round();
  }

  /// Width/height of the first video stream, via FFprobe.
  /// Returns null when the file cannot be probed or has no video stream.
  /// Used by the exporter so canvas 'source' can size the export from
  /// the real first clip instead of falling back to 16:9.
  static Future<({int width, int height})?> getVideoSize(
    String mediaPath,
  ) async {
    final session = await FFprobeKit.getMediaInformation(mediaPath);
    final info = session.getMediaInformation();
    final streams = info?.getStreams();
    if (streams == null) return null;
    for (final stream in streams) {
      if (stream.getType() == 'video') {
        final w = stream.getWidth();
        final h = stream.getHeight();
        if (w != null && h != null && w > 0 && h > 0) {
          return (width: w, height: h);
        }
      }
    }
    return null;
  }

  /// Returns true when [path] has an audio stream.
  static Future<bool> hasAudio(String videoPath) async {
    final session = await FFprobeKit.getMediaInformation(videoPath);
    final info = session.getMediaInformation();
    final streams = info?.getStreams();
    if (streams == null) return false;
    return streams.any((s) => s.getType() == 'audio');
  }

  /// Extracts the audio track of [videoPath] into an AAC file at
  /// [outPath]. Returns true on success. Used for detached-audio
  /// editing (the extracted file can be mixed back in as an audio track).
  static Future<bool> extractAudio(String videoPath, String outPath) async {
    final session = await FFmpegKit.execute(
      '-y -i ${_quote(videoPath)} -vn -ac 2 -ar 44100 -c:a aac '
      '${_quote(outPath)}',
    );
    final rc = await session.getReturnCode();
    return ReturnCode.isSuccess(rc) && await File(outPath).exists();
  }

  /// Finds a readable TTF font on the device for FFmpeg drawtext.
  /// Android system fonts live in /system/fonts.
  ///
  /// Kept for compatibility / diagnostics only — export no longer relies
  /// on it (see VideoExporter, which loads a bundled font from assets,
  /// P0-13/P0-14). A system font is never guaranteed to exist.
  static Future<String?> findSystemFont() async {
    const candidates = <String>[
      '/system/fonts/Roboto-Regular.ttf',
      '/system/fonts/DroidSans.ttf',
      '/system/fonts/NotoSans-Regular.ttf',
      '/system/fonts/RobotoStatic-Regular.ttf',
    ];
    for (final path in candidates) {
      if (await File(path).exists()) return path;
    }
    return null;
  }
}
