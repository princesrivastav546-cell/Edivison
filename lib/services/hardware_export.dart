import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart'
    show EventChannel, MethodChannel, PlatformException, rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/project.dart';
import 'media_service.dart';
import 'sticker_renderer.dart';

/// Thrown when an export fails. [details] carries extra detail from the
/// hardware engine so the user (or a bug report) can see what went wrong.
class ExportException implements Exception {
  ExportException(this.message, [this.details = '']);

  final String message;
  final String details;

  @override
  String toString() => 'ExportException: $message\n$details';
}

/// Exports a [ProjectData] to a single MP4 file with the Android
/// hardware video engine (MediaCodec, Kotlin side) over the
/// `com.edivison.app/hardware_export` method/event channels.
///
/// The Dart side owns everything that is not native encoding: validation,
/// the export canvas, the transition-overlap timeline math, font loading
/// and sticker rendering, and the per-clip colour matrices (see
/// [FilterPreset.combinedMatrix]). The job map it sends already carries
/// ADJUSTED text/sticker/overlay times (shifted back by the transition
/// overlap, see [_export]) and RAW clip data — the engine just uses the
/// times and clips as given.
///
/// Anchor rule (shared with the preview): TextOverlay.x/y and
/// StickerItem.x/y are the CENTRE of the overlay as a fraction of the
/// frame.
class HardwareExporter {
  static const _method =
      MethodChannel('com.edivison.app/hardware_export');
  static const _events =
      EventChannel('com.edivison.app/hardware_export/events');

  static bool _exporting = false;
  static bool _cancelRequested = false;
  static Completer<File>? _activeExport;

  /// True while an export is running. The UI uses this (with
  /// [cancelExport]) so a second export cannot start while one is in
  /// flight (P0-5).
  static bool get isExporting => _exporting;

  /// Cancels the running export, if any. The in-flight [export] call
  /// then throws an [ExportException] with message 'Export cancelled.'.
  static Future<void> cancelExport() async {
    _cancelRequested = true;
    try {
      await _method.invokeMethod<void>('cancelExport');
    } catch (_) {
      // The engine may already have finished; the completer below is
      // what the in-flight export actually observes.
    }
    final active = _activeExport;
    if (active != null && !active.isCompleted) {
      active.completeError(ExportException('Export cancelled.'));
    }
  }

  /// Runs the export. [onProgress] gets 0.0 - 1.0. Returns the exported
  /// file. Throws [ExportException] on failure.
  ///
  /// [heightOverride] exports at a different height without changing the
  /// saved project (used by the 720p fast retry). [bitrateKbpsOverride]
  /// overrides [ProjectData.exportBitrateKbps] (0 == engine default);
  /// the UI passes a lower bitrate here for the 'fast' speed choice.
  static Future<File> export(
    ProjectData project, {
    required void Function(double progress) onProgress,
    void Function(String warning)? onWarning,
    int? heightOverride,
    int? bitrateKbpsOverride,
  }) async {
    if (_exporting) {
      throw ExportException('Export already in progress');
    }
    if (project.clips.isEmpty) {
      throw ExportException('Add a video clip before exporting.');
    }
    if (project.hasMissingMedia) {
      throw ExportException(
        'Some video files are missing from this device. '
        'Re-link or remove the missing clips and try again.',
      );
    }
    _exporting = true;
    _cancelRequested = false;
    try {
      return await _export(
        project,
        onProgress: onProgress,
        onWarning: onWarning,
        heightOverride: heightOverride,
        bitrateKbpsOverride: bitrateKbpsOverride,
      );
    } finally {
      _exporting = false;
      _activeExport = null;
    }
  }

  /// Hardware health check: asks the engine whether a hardware encoder
  /// is available on this phone. Run before the real export so a device
  /// with no usable encoder fails fast with a plain-language message
  /// instead of running the big job into a wall. Throws
  /// [ExportException] when the check fails.
  static Future<void> preflight() async {
    Map<dynamic, dynamic>? result;
    try {
      result = await _method.invokeMethod<Map>('preflight');
    } on PlatformException catch (e) {
      throw ExportException(
        'Video processing could not start on this phone, so the export '
        'cannot run. Try closing the app completely and exporting again.',
        e.message ?? e.code,
      );
    }
    if (result == null || result['supported'] != true) {
      throw ExportException(
        (result?['reason'] as String?) ??
            'Video processing is not supported on this phone, so the '
                'export cannot run.',
      );
    }
  }

  static Future<File> _export(
    ProjectData project, {
    required void Function(double progress) onProgress,
    void Function(String warning)? onWarning,
    int? heightOverride,
    int? bitrateKbpsOverride,
  }) async {
    final warnings = <String>[];

    // Effective export size. Canvas 'source' sizes the canvas from the
    // FIRST clip's real aspect (probed via MediaService), so a 9:16 reel
    // exports as 9:16 (e.g. 1080x1920) instead of letterboxed 16:9.
    // Falls back to the model's 16:9 default when the probe fails.
    final exportHeight = heightOverride ?? project.exportHeight;
    var exportWidth = project.exportWidth;
    if (project.canvas == 'source' && project.clips.isNotEmpty) {
      final size =
          await MediaService.getVideoSize(project.clips.first.path);
      if (size != null) {
        final w =
            (exportHeight * size.width / size.height / 2).round() * 2;
        if (w >= 2) exportWidth = w;
      }
    }
    final fps = project.exportFps > 0 ? project.exportFps : 30;
    final bitrateKbps = bitrateKbpsOverride ?? project.exportBitrateKbps;

    // Overlay files must exist (missing overlay media is a hard error,
    // never a silently dropped overlay).
    if (project.overlays.any((o) => !File(o.path).existsSync())) {
      throw ExportException(
        'An overlay image or video is missing from this device. '
        'Remove the overlay and try again.',
      );
    }

    // Transition overlap (same math as the old FFmpeg export): 0.5 s,
    // but never more than half of the shortest clip. The overlap
    // compresses the output timeline by overlapMs per boundary, so an
    // overlay time that falls after a boundary must be shifted back by
    // that much — the job below already carries adjusted times.
    final clips = project.clips;
    final useTransition =
        project.transition != TransitionType.none && clips.length > 1;
    final shortestMs =
        clips.map((c) => c.outputMs).reduce((a, b) => a < b ? a : b);
    final overlapMs =
        useTransition ? math.min(500.0, shortestMs * 0.5) : 0.0;
    final sumOutputMs = clips.fold(0.0, (s, c) => s + c.outputMs);
    var totalMs = sumOutputMs;
    if (useTransition) totalMs -= overlapMs * (clips.length - 1);

    final boundaries = <double>[];
    var acc = 0.0;
    for (var i = 0; i < clips.length - 1; i++) {
      acc += clips[i].outputMs;
      boundaries.add(acc);
    }

    double adjustMs(double t) {
      var shift = 0.0;
      for (final b in boundaries) {
        if (t >= b) shift += overlapMs;
      }
      return math.max(0.0, t - shift);
    }

    // Bundled fonts for the engine's text rendering (P0-13/P0-14):
    // load the font for every family the texts use out of the app
    // assets. If a font cannot be loaded the export FAILS with a clear
    // message — text is never silently skipped.
    final fontFiles = <String, String>{};
    for (final text in project.texts) {
      if (fontFiles.containsKey(text.fontFamily)) continue;
      try {
        fontFiles[text.fontFamily] =
            await _bundledFontFile(text.fontFamily);
      } on Exception catch (e) {
        throw ExportException(
          'Could not load the bundled font "${text.fontFamily}" for '
          'text overlays ($e). Text cannot be drawn without a font.',
        );
      }
      if (!_knownFontFamilies.contains(text.fontFamily)) {
        warnings.add(
          'Unknown font "${text.fontFamily}" — using Roboto instead.',
        );
      }
    }

    // Render sticker PNGs up front (the engine cannot draw colour
    // emoji). A failed render is a hard error now, not a silently
    // dropped sticker (P0-14).
    final stickerPaths = <String?>[];
    final stickerSizes = <double>[];
    for (final sticker in project.stickers) {
      final sizePx = math.max(
        24.0,
        sticker.size * exportHeight / 1080.0,
      );
      final rendered =
          await StickerRenderer.renderEmoji(sticker.emoji, sizePx);
      if (rendered == null) {
        throw ExportException(
          'Could not render the sticker "${sticker.emoji}". '
          'Remove it and try again.',
        );
      }
      stickerPaths.add(rendered);
      stickerSizes.add(sizePx);
    }

    final job = _buildJob(
      project: project,
      fontFiles: fontFiles,
      stickerPaths: stickerPaths,
      stickerSizes: stickerSizes,
      exportWidth: exportWidth,
      exportHeight: exportHeight,
      fps: fps,
      bitrateKbps: bitrateKbps,
      totalMs: totalMs,
      sumOutputMs: sumOutputMs,
      overlapMs: overlapMs,
      adjustMs: adjustMs,
    );

    final tempDir = await getTemporaryDirectory();
    final outputPath = p.join(
      tempDir.path,
      'edivison_export_${DateTime.now().millisecondsSinceEpoch}.mp4',
    );

    final completer = Completer<File>();
    _activeExport = completer;
    StreamSubscription<dynamic>? sub;
    sub = _events.receiveBroadcastStream().listen(
      (event) {
        if (event is! Map) return;
        switch (event['type']) {
          case 'progress':
            final p = event['progress'];
            if (p is num) {
              onProgress(p.toDouble().clamp(0.0, 1.0).toDouble());
            }
          case 'warning':
            final message = event['message'];
            if (message is String) onWarning?.call(message);
          case 'done':
            final path = event['path'];
            if (path is String && path.isNotEmpty) {
              if (!completer.isCompleted) completer.complete(File(path));
            } else if (!completer.isCompleted) {
              completer.completeError(
                ExportException('Export finished without a file.'),
              );
            }
          case 'error':
            if (!completer.isCompleted) {
              final message = event['message'] as String? ??
                  'Export failed. Please try again.';
              final details = event['details'] as String? ?? '';
              completer.completeError(
                _cancelRequested
                    ? ExportException('Export cancelled.', details)
                    : ExportException(message, details),
              );
            }
        }
      },
      onError: (Object e) {
        if (!completer.isCompleted) {
          completer.completeError(ExportException('Export failed: $e'));
        }
      },
    );

    try {
      Map<dynamic, dynamic>? started;
      try {
        started = await _method.invokeMethod<Map>(
          'startExport',
          {'job': job, 'outputPath': outputPath},
        );
      } on PlatformException catch (e) {
        throw ExportException(
          'Export failed to start: ${e.message ?? e.code}',
        );
      }
      if (started == null || started['started'] != true) {
        throw ExportException(
          (started?['error'] as String?) ??
              'Export failed to start. Please try again.',
        );
      }
      final outFile = await completer.future;
      if (!await outFile.exists() || await outFile.length() == 0) {
        throw ExportException('Export failed. Please try again.');
      }

      // Output verification: the file must be about as long as the
      // timeline. A wild mismatch (e.g. a 2 s file for a 30 s edit)
      // means something went wrong mid-render — warn, don't fail, since
      // the file itself is playable.
      final actualMs = await MediaService.getDurationMs(outFile.path);
      if (actualMs != null) {
        final diff = (actualMs - totalMs).abs();
        if (diff > math.max(2000.0, totalMs * 0.15)) {
          warnings.add(
            'The exported video is ${(actualMs / 1000).toStringAsFixed(1)}s '
            'long but the timeline is ${(totalMs / 1000).toStringAsFixed(1)}s '
            '— please check the end of the video.',
          );
        }
      }

      for (final w in warnings) {
        onWarning?.call(w);
      }
      onProgress(1.0);
      return outFile;
    } finally {
      await sub.cancel();
    }
  }

  /// Builds the export job map the hardware engine parses. Clip data is
  /// RAW (unadjusted); only text/sticker/overlay times are pre-adjusted
  /// by [adjustMs] for the transition overlap. Font sizes are sent in
  /// export pixels (scaled by exportHeight / 1080, min 24); sticker
  /// sizes are the rendered PNG pixel sizes.
  static Map<String, dynamic> _buildJob({
    required ProjectData project,
    required Map<String, String> fontFiles,
    required List<String?> stickerPaths,
    required List<double> stickerSizes,
    required int exportWidth,
    required int exportHeight,
    required int fps,
    required int bitrateKbps,
    required double totalMs,
    required double sumOutputMs,
    required double overlapMs,
    required double Function(double) adjustMs,
  }) {
    final clips = <Map<String, dynamic>>[];
    for (final clip in project.clips) {
      final combined = FilterPreset.combinedMatrix(
        preset: FilterPreset.byId(clip.filterId),
        intensity: project.filterIntensity,
        brightness: project.brightness,
        contrast: project.contrast,
        saturation: project.saturation,
      );
      clips.add({
        'path': clip.path,
        'trimStartMs': clip.trimStartMs,
        'trimEndMs': clip.trimEndMs,
        'speed': clip.speed,
        'speedSegments': clip.speedSegments
            .map((s) => {
                  'startMs': s.startMs,
                  'endMs': s.endMs,
                  'speed': s.speed,
                })
            .toList(),
        'reverse': clip.reverse,
        'freezeMs': clip.freezeMs,
        'volume': clip.volume,
        'muted': clip.muted,
        'fadeInMs': clip.fadeInMs,
        'fadeOutMs': clip.fadeOutMs,
        'filterId': clip.filterId,
        'colorMatrix': combined.matrix16,
        'colorOffset': combined.offset4,
        'chromaKey': clip.chromaKey,
      });
    }

    final texts = <Map<String, dynamic>>[];
    for (final text in project.texts) {
      final startMs = adjustMs(math.max(0, text.startMs).toDouble());
      final endMs = adjustMs(
        (text.endMs > 0 ? text.endMs : sumOutputMs).toDouble(),
      );
      if (endMs <= startMs) continue;
      texts.add({
        'text': text.text,
        'fontPath': fontFiles[text.fontFamily] ??
            fontFiles['Roboto'] ??
            fontFiles.values.first,
        'fontSize': math.max(24.0, text.fontSize * exportHeight / 1080.0),
        'color': text.color,
        'x': text.x,
        'y': text.y,
        'startMs': startMs,
        'endMs': endMs,
        'animation': text.animation,
        'keyframes': text.keyframes
            .map((k) => {
                  'timeMs': k.timeMs,
                  'x': k.x,
                  'y': k.y,
                  'scale': k.scale,
                  'opacity': k.opacity,
                })
            .toList(),
      });
    }

    final stickers = <Map<String, dynamic>>[];
    for (var i = 0; i < project.stickers.length; i++) {
      if (stickerPaths[i] == null) continue;
      final sticker = project.stickers[i];
      final startMs = adjustMs(math.max(0, sticker.startMs).toDouble());
      final endMs = adjustMs(
        (sticker.endMs > 0 ? sticker.endMs : sumOutputMs).toDouble(),
      );
      if (endMs <= startMs) continue;
      stickers.add({
        'imagePath': stickerPaths[i]!,
        'x': sticker.x,
        'y': sticker.y,
        'size': stickerSizes[i],
        'startMs': startMs,
        'endMs': endMs,
        'keyframes': sticker.keyframes
            .map((k) => {
                  'timeMs': k.timeMs,
                  'x': k.x,
                  'y': k.y,
                  'scale': k.scale,
                  'opacity': k.opacity,
                })
            .toList(),
      });
    }

    final overlays = <Map<String, dynamic>>[];
    for (final overlay in project.overlays) {
      final startMs = adjustMs(math.max(0, overlay.startMs).toDouble());
      final endMs = adjustMs(
        (overlay.endMs > 0 ? overlay.endMs : sumOutputMs).toDouble(),
      );
      if (endMs <= startMs) continue;
      overlays.add({
        'path': overlay.path,
        'isVideo': overlay.isVideo,
        'x': overlay.x,
        'y': overlay.y,
        'widthFrac': overlay.widthFrac,
        'startMs': startMs,
        'endMs': endMs,
        'volume': overlay.volume,
      });
    }

    return <String, dynamic>{
      'outputWidth': exportWidth,
      'outputHeight': exportHeight,
      'fps': fps,
      'bitrateKbps': bitrateKbps,
      'totalMs': totalMs,
      'rotation': project.rotation,
      'flipH': project.flipH,
      'flipV': project.flipV,
      'transition': {
        'type': project.transition.name,
        'durationMs': overlapMs,
      },
      'chroma': {
        'color': project.chromaColor,
        'similarity': project.chromaSimilarity,
        'blend': project.chromaBlend,
      },
      'clips': clips,
      'texts': texts,
      'stickers': stickers,
      'overlays': overlays,
      'music': project.musicPath != null
          ? {
              'path': project.musicPath!,
              'volume': project.musicVolume,
              'trimStartMs': project.musicTrimStartMs,
              'offsetMs': project.musicOffsetMs,
            }
          : null,
      'voiceover': project.voiceoverPath != null
          ? {
              'path': project.voiceoverPath!,
              'volume': project.voiceoverVolume,
            }
          : null,
      'audioTracks': project.audioTracks
          .map((t) => {
                'path': t.path,
                'startMs': t.startMs,
                'volume': t.volume,
                'trimStartMs': t.trimStartMs,
                'trimEndMs': t.trimEndMs,
              })
          .toList(),
    };
  }

  // ------------------------------------------------------------------
  // Bundled fonts (P0-13)
  // ------------------------------------------------------------------

  static const _knownFontFamilies = <String>{
    'Roboto',
    'DejaVuSans',
    'NotoSansDevanagari',
  };

  static const _fontAssets = <String, String>{
    'Roboto': 'assets/fonts/Roboto-Regular.ttf',
    'DejaVuSans': 'assets/fonts/DejaVuSans.ttf',
    'NotoSansDevanagari': 'assets/fonts/NotoSansDevanagari-Regular.ttf',
  };

  static final _fontFileCache = <String, String>{};

  /// Loads a bundled font from assets into a temp file the hardware
  /// engine can read and returns its path. Unknown families fall back
  /// to Roboto.
  static Future<String> _bundledFontFile(String family) async {
    if (_fontFileCache.containsKey(family)) return _fontFileCache[family]!;
    final asset = _fontAssets[family] ?? _fontAssets['Roboto']!;
    final bytes = await rootBundle.load(asset);
    final dir = await getTemporaryDirectory();
    final fontsDir = Directory(p.join(dir.path, 'edivison_fonts'));
    if (!await fontsDir.exists()) await fontsDir.create(recursive: true);
    final file = File(p.join(fontsDir.path, p.basename(asset)));
    await file.writeAsBytes(bytes.buffer.asUint8List());
    _fontFileCache[family] = file.path;
    return file.path;
  }
}
