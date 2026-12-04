import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Small media helpers used by the editor UI: thumbnails, audio waveforms
/// and duration lookups. Everything runs on-device through the hardware
/// engine's platform channel (`com.edivison.app/hardware_export`).
///
/// All methods are best-effort: they return null / false on failure and
/// never throw — callers already treat null as "no waveform / flat line".
class MediaService {
  MediaService._();

  static const _method =
      MethodChannel('com.edivison.app/hardware_export');

  static Future<Directory> get _cacheDir async {
    final dir = await getTemporaryDirectory();
    final thumbs = Directory(p.join(dir.path, 'edivison_thumbs'));
    if (!await thumbs.exists()) await thumbs.create(recursive: true);
    return thumbs;
  }

  /// Probes [path] via the engine. Returns null when the file cannot be
  /// probed. Never throws.
  static Future<Map<String, dynamic>?> _probe(String path) async {
    try {
      final result = await _method.invokeMethod<Map>(
        'probeMedia',
        {'path': path},
      );
      if (result == null) return null;
      return result.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      return null;
    }
  }

  /// Extracts one frame from [videoPath] at [atMs] and saves it as a JPEG.
  /// Returns the thumbnail file path, or null on failure. Thumbnails are
  /// cached in the temp dir (same filenames as before, so existing caches
  /// keep working).
  static Future<String?> makeThumbnail(String videoPath, int atMs) async {
    try {
      final dir = await _cacheDir;
      final out = p.join(
        dir.path,
        '${videoPath.hashCode}_$atMs.jpg',
      );
      if (await File(out).exists()) return out;
      final ok = await _method.invokeMethod<bool>(
        'makeThumbnail',
        {'path': videoPath, 'atMs': atMs, 'outPath': out},
      );
      if (ok == true && await File(out).exists()) return out;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Renders a real audio waveform image for [videoPath]. Returns the
  /// PNG path, or null on failure. Cached in the temp dir (same filename
  /// as before, so existing caches keep working).
  static Future<String?> makeWaveform(String videoPath) async {
    try {
      final dir = await _cacheDir;
      final out = p.join(dir.path, '${videoPath.hashCode}_wave.png');
      if (await File(out).exists()) return out;
      final ok = await _method.invokeMethod<bool>(
        'makeWaveform',
        {
          'path': videoPath,
          'outPath': out,
          'width': 1200,
          'height': 160,
        },
      );
      if (ok == true && await File(out).exists()) return out;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Duration of a media file in milliseconds. Returns null when the
  /// file cannot be probed.
  static Future<int?> getDurationMs(String mediaPath) async {
    final probe = await _probe(mediaPath);
    final durationMs = probe?['durationMs'];
    if (durationMs is num) return durationMs.toInt();
    return null;
  }

  /// Width/height of the first video stream. Returns null when the file
  /// cannot be probed or has no video stream. Used by the exporter so
  /// canvas 'source' can size the export from the real first clip
  /// instead of falling back to 16:9.
  ///
  /// The probe reports CODED (unrotated) dimensions plus a rotation,
  /// so a portrait phone video comes back as e.g. 1920x1080 with
  /// rotation 90 — the DISPLAY size is 1080x1920. The hardware engine
  /// applies the rotation itself when drawing, so the display size is
  /// what the export canvas must use; without the swap a 9:16 reel
  /// would export as a 16:9 landscape frame with the portrait video
  /// letterboxed inside it.
  static Future<({int width, int height})?> getVideoSize(
    String mediaPath,
  ) async {
    final probe = await _probe(mediaPath);
    final w = probe?['width'];
    final h = probe?['height'];
    if (w is num && h is num && w > 0 && h > 0) {
      final rotation = probe?['rotation'];
      final swapped = rotation is num && (rotation.toInt() % 180 != 0);
      if (swapped) {
        return (width: h.toInt(), height: w.toInt());
      }
      return (width: w.toInt(), height: h.toInt());
    }
    return null;
  }

  /// Returns true when [path] has an audio stream.
  static Future<bool> hasAudio(String videoPath) async {
    final probe = await _probe(videoPath);
    return probe?['hasAudio'] == true;
  }

  /// Extracts the audio track of [videoPath] into an audio file at
  /// [outPath]. Returns true on success. Used for detached-audio
  /// editing (the extracted file can be mixed back in as an audio track).
  static Future<bool> extractAudio(String videoPath, String outPath) async {
    try {
      final ok = await _method.invokeMethod<bool>(
        'extractAudio',
        {'path': videoPath, 'outPath': outPath},
      );
      return ok == true && await File(outPath).exists();
    } catch (_) {
      return false;
    }
  }

  /// Finds a readable TTF font on the device.
  ///
  /// Compatibility-only stub — export no longer relies on it (see
  /// HardwareExporter, which loads a bundled font from assets, P0-13 /
  /// P0-14). A system font is never guaranteed to exist. Always returns
  /// null.
  static Future<String?> findSystemFont() async => null;
}
