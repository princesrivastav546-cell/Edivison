import 'dart:io';
import 'dart:math' as math;

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/project.dart';
import 'ffmpeg_service.dart';
import 'sticker_renderer.dart';

/// Thrown when an export fails. [details] carries the last FFmpeg log lines
/// so the user (or a bug report) can see what went wrong.
class ExportException implements Exception {
  ExportException(this.message, [this.details = '']);

  final String message;
  final String details;

  @override
  String toString() => 'ExportException: $message\n$details';
}

/// Exports a [ProjectData] to a single MP4 file with one FFmpeg run.
///
/// The whole edit is built as one filter_complex graph:
/// per-clip trim -> speed (plain or per-segment speed curve) -> reverse /
/// freeze -> filter preset (+ intensity + adjustments) -> rotate/flip ->
/// scale+pad to one common canvas -> chroma key -> 30fps, then either
/// concat or xfade/acrossfade between clips, then text overlays
/// (drawtext, centre-anchored, keyframed), stickers (overlay of rendered
/// PNGs) and the music / voiceover / extra-track mix (amix).
/// Output is H.264 (libx264) + AAC, with +faststart so the file plays
/// immediately in the Gallery.
///
/// Anchor rule (shared with the preview): TextOverlay.x/y and
/// StickerItem.x/y are the CENTRE of the overlay as a fraction of the
/// frame, so drawtext uses `x='w*<x>-text_w/2'` and overlay uses
/// `x='W*<x>-w/2'` (same for y).
class VideoExporter {
  static bool _exporting = false;

  /// True while an export is running. The UI uses this (with
  /// [cancelExport]) so a second export cannot start while one is in
  /// flight (P0-5).
  static bool get isExporting => _exporting;

  /// Cancels the running export, if any (FFmpegKit.cancel()). The
  /// in-flight [export] call then throws an [ExportException] with
  /// message 'Export cancelled.'.
  static Future<void> cancelExport() async {
    await FFmpegKit.cancel();
  }

  /// Runs the export. [onProgress] gets 0.0 - 1.0. Returns the exported
  /// file. Throws [ExportException] on failure.
  ///
  /// [preset] is the x264 preset ('veryfast' default, 'ultrafast' for the
  /// fast retry); [scaleFlags] is the scaler used in the canvas scale
  /// ('lanczos' default, 'bilinear' for the fast retry). [heightOverride]
  /// exports at a different height without changing the saved project
  /// (used by the 720p fast retry).
  static Future<File> export(
    ProjectData project, {
    required void Function(double progress) onProgress,
    void Function(String warning)? onWarning,
    String preset = 'veryfast',
    String scaleFlags = 'lanczos',
    int? heightOverride,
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
    try {
      return await _export(
        project,
        onProgress: onProgress,
        onWarning: onWarning,
        preset: preset,
        scaleFlags: scaleFlags,
        heightOverride: heightOverride,
      );
    } finally {
      _exporting = false;
    }
  }

  /// Tiny FFmpeg health check: encodes ~1 s of generated test video to
  /// a temp MP4. Run before the real export so a device where FFmpegKit
  /// cannot start at all fails fast with a plain-language message
  /// instead of running the big job into a wall. Throws
  /// [ExportException] when the check fails. Kept deliberately cheap
  /// (320x240, ultrafast, 2 threads) so it finishes in well under 2 s.
  static Future<void> preflight() async {
    final tempDir = await getTemporaryDirectory();
    final outPath = p.join(tempDir.path, 'edivison_preflight.mp4');
    final session = await FFmpegKit.execute(
      '-y -f lavfi -i testsrc=duration=1:size=320x240:rate=30 '
      '-c:v libx264 -preset ultrafast -pix_fmt yuv420p -threads 2 '
      '${_q(outPath)}',
    );
    final rc = await session.getReturnCode();
    final outFile = File(outPath);
    final ok = ReturnCode.isSuccess(rc) &&
        await outFile.exists() &&
        await outFile.length() > 0;
    try {
      if (await outFile.exists()) await outFile.delete();
    } catch (_) {}
    if (!ok) {
      final allLogs = await session.getAllLogs();
      final tail = allLogs.map((l) => l.getMessage()).toList();
      final kept = tail.length > 100
          ? tail.sublist(tail.length - 100)
          : tail;
      throw ExportException(
        'Video processing could not start on this phone, so the export '
        'cannot run. Try closing the app completely and exporting again.',
        kept.join('\n'),
      );
    }
  }

  static Future<File> _export(
    ProjectData project, {
    required void Function(double progress) onProgress,
    void Function(String warning)? onWarning,
    String preset = 'veryfast',
    String scaleFlags = 'lanczos',
    int? heightOverride,
  }) async {
    final warnings = <String>[];

    // Effective export size. Canvas 'source' sizes the canvas from the
    // FIRST clip's real aspect (probed via FFprobe), so a 9:16 reel
    // exports as 9:16 (e.g. 1080x1920) instead of letterboxed 16:9.
    // Falls back to the model's 16:9 default when the probe fails.
    final exportHeight = heightOverride ?? project.exportHeight;
    var exportWidth = project.exportWidth;
    if (project.canvas == 'source' && project.clips.isNotEmpty) {
      final size =
          await FfmpegService.getVideoSize(project.clips.first.path);
      if (size != null) {
        final w =
            (exportHeight * size.width / size.height / 2).round() * 2;
        if (w >= 2) exportWidth = w;
      }
    }

    // Probe which clips actually have an audio stream.
    final hasAudio = <bool>[];
    for (final clip in project.clips) {
      hasAudio.add(await FfmpegService.hasAudio(clip.path));
    }

    // Overlay files must exist, and video overlays need their audio
    // probed up front like the clips (missing overlay media is a hard
    // error, never a silently dropped overlay).
    if (project.overlays.any((o) => !File(o.path).existsSync())) {
      throw ExportException(
        'An overlay image or video is missing from this device. '
        'Remove the overlay and try again.',
      );
    }
    final overlayHasAudio = <bool>[];
    for (final overlay in project.overlays) {
      overlayHasAudio.add(
        overlay.isVideo && await FfmpegService.hasAudio(overlay.path),
      );
    }

    // Bundled fonts for drawtext (P0-13/P0-14): load the font for every
    // family the texts use out of the app assets. If a font cannot be
    // loaded the export FAILS with a clear message — text is never
    // silently skipped.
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

    // Render sticker PNGs up front (FFmpeg cannot draw colour emoji).
    // A failed render is a hard error now, not a silently dropped
    // sticker (P0-14).
    final stickerPaths = <String?>[];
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
    }

    final spec = _buildCommand(
      project: project,
      hasAudio: hasAudio,
      overlayHasAudio: overlayHasAudio,
      fontFiles: fontFiles,
      stickerPaths: stickerPaths,
      exportWidth: exportWidth,
      exportHeight: exportHeight,
      preset: preset,
      scaleFlags: scaleFlags,
    );

    final tempDir = await getTemporaryDirectory();
    final outPath = p.join(
      tempDir.path,
      'edivison_export_${DateTime.now().millisecondsSinceEpoch}.mp4',
    );
    final command = '${spec.command} ${_q(outPath)}';

    final logs = <String>[];
    final session = await FFmpegKit.executeAsync(
      command,
      (session) async {},
      (log) {
        logs.add(log.getMessage());
        if (logs.length > 100) logs.removeAt(0);
      },
      (stats) {
        final time = stats.getTime();
        if (time > 0 && spec.totalMs > 0) {
          onProgress((time / spec.totalMs).clamp(0.0, 1.0).toDouble());
        }
      },
    );
    final rc = await session.getReturnCode();
    if (ReturnCode.isCancel(rc)) {
      throw ExportException('Export cancelled.', logs.join('\n'));
    }
    if (!ReturnCode.isSuccess(rc)) {
      throw ExportException(
        'Export failed (code ${rc?.getValue()}). Please try again.',
        _failureDetails(command, logs),
      );
    }

    // executeAsync returns after the session finishes; check the result
    // with a fresh look at the output file.
    final outFile = File(outPath);
    if (!await outFile.exists() || await outFile.length() == 0) {
      throw ExportException(
        'Export failed (code ${rc?.getValue()}). Please try again.',
        _failureDetails(command, logs),
      );
    }

    // Output verification: the file must be about as long as the
    // timeline. A wild mismatch (e.g. a 2 s file for a 30 s edit) means
    // something went wrong mid-render — warn, don't fail, since the
    // file itself is playable.
    final actualMs = await FfmpegService.getDurationMs(outPath);
    if (actualMs != null) {
      final diff = (actualMs - spec.totalMs).abs();
      if (diff > math.max(2000.0, spec.totalMs * 0.15)) {
        warnings.add(
          'The exported video is ${(actualMs / 1000).toStringAsFixed(1)}s '
          'long but the timeline is ${(spec.totalMs / 1000).toStringAsFixed(1)}s '
          '— please check the end of the video.',
        );
      }
    }

    for (final w in warnings) {
      onWarning?.call(w);
    }
    onProgress(1.0);
    return outFile;
  }

  /// Failure details shown in the export sheet: the full FFmpeg command
  /// plus the last log lines, so the cause is diagnosable. Paths are the
  /// user's own files.
  static String _failureDetails(String command, List<String> logs) =>
      'Command:\n$command\n\nLast ${logs.length} log lines:\n${logs.join('\n')}';
  static String _q(String path) => "'${path.replaceAll("'", "'\\''")}'";

  static String _sec(double ms) => (ms / 1000).toStringAsFixed(3);

  /// Formats a number for an FFmpeg expression: no trailing zeros,
  /// '.' as the decimal separator, never scientific notation.
  static String _num(double v) {
    if (v == v.truncateToDouble()) return v.truncate().toString();
    var s = v.toStringAsFixed(3);
    while (s.endsWith('0')) {
      s = s.substring(0, s.length - 1);
    }
    if (s.endsWith('.')) s = s.substring(0, s.length - 1);
    return s;
  }

  /// Escapes free text for FFmpeg's drawtext filter.
  ///
  /// Note: a double-quote (") needs NO escaping here — the whole
  /// filter_complex is wrapped in double quotes on the command line and
  /// [_escapeFilterComplex] escapes `"` for that layer, after which the
  /// quote lands inside drawtext's single-quoted text='...' value where
  /// it is literal (verified against FFmpeg 8.1.2, the version FFmpegKit
  /// ships). Escaping it here as well would double-escape and break the
  /// command line.
  static String _escapeDrawText(String text) => text
      .replaceAll('\\', '\\\\')
      .replaceAll("'", "\\'")
      .replaceAll(':', '\\:')
      .replaceAll('%', '\\%')
      .replaceAll('\n', ' ');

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

  /// Loads a bundled font from assets into a temp file FFmpeg can read
  /// and returns its path. Unknown families fall back to Roboto.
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

  // ------------------------------------------------------------------
  // Expression helpers (keyframes / animations)
  // ------------------------------------------------------------------

  /// Builds a linear-interpolation expression over keyframes for one
  /// property, evaluated at time [tVar] — an FFmpeg expression for the
  /// seconds since the overlay start, e.g. `(t-0.500)`.
  /// Returns null when the keyframes carry fewer than 2 values for this
  /// property (then the overlay is static for it).
  ///
  /// [valueOf] picks the property (x, y, scale, opacity) from a
  /// keyframe; null means "keep the base value". [base] is the value
  /// before the first keyframe.
  static String? _keyframeExpr(
    List<Keyframe> keyframes,
    double? Function(Keyframe k) valueOf,
    double base,
    String tVar,
  ) {
    final points = <_Point>[];
    for (final k in keyframes) {
      final v = valueOf(k);
      if (v == null) continue;
      final t = k.timeMs / 1000.0;
      if (points.isNotEmpty && points.last.t == t) {
        points.last = _Point(t, v); // same instant: last one wins
      } else {
        points.add(_Point(t, v));
      }
    }
    if (points.length < 2) return null;
    points.sort((a, b) => a.t.compareTo(b.t));
    if (points.first.t > 0) {
      points.insert(0, _Point(0, base));
    }
    // if(cond, a, b) chains, innermost else = last value (hold).
    var expr = _num(points.last.v);
    for (var i = points.length - 2; i >= 0; i--) {
      final a = points[i];
      final b = points[i + 1];
      final span = b.t - a.t;
      final slope = span > 0
          ? '${_num(a.v)}+(${_num(b.v)}-${_num(a.v)})*($tVar-${_num(a.t)})/${_num(span)}'
          : _num(b.v);
      expr = 'if(lt($tVar,${_num(b.t)}),$slope,$expr)';
    }
    return expr;
  }

  /// atempo only accepts 0.5 - 2.0, so split an out-of-range speed into
  /// a chain of in-range factors (e.g. 4.0 -> atempo=2.0,atempo=2.0,
  /// 0.25 -> atempo=0.5,atempo=0.5).
  static String _atempoChain(double speed) {
    var s = speed.clamp(0.25, 4.0).toDouble();
    final factors = <double>[];
    while (s > 2.0) {
      factors.add(2.0);
      s /= 2.0;
    }
    while (s < 0.5) {
      factors.add(0.5);
      s *= 2.0;
    }
    factors.add(s);
    return factors.map((f) => 'atempo=${_num(f)}').join(',');
  }

  /// The (startMs, endMs, speed) pieces that cover a clip's trimmed
  /// range. [SpeedSegment] times are in TRIMMED-CLIP SOURCE ms
  /// (0 == clip.trimStartMs); gaps between segments play at the clip's
  /// plain [VideoClip.speed]. Empty speedSegments -> one whole-clip piece.
  static List<_SpeedPiece> _speedPieces(VideoClip clip) {
    final trimmed = clip.trimmedMs;
    if (clip.speedSegments.isEmpty) {
      return <_SpeedPiece>[_SpeedPiece(0, trimmed, clip.speed)];
    }
    final segs = List<SpeedSegment>.of(clip.speedSegments)
      ..sort((a, b) => a.startMs.compareTo(b.startMs));
    final pieces = <_SpeedPiece>[];
    var coveredUntil = 0;
    for (final seg in segs) {
      final s = math.min(math.max(seg.startMs, 0), trimmed);
      final e = math.min(math.max(seg.endMs, 0), trimmed);
      if (e <= s) continue;
      if (s > coveredUntil) {
        pieces.add(_SpeedPiece(coveredUntil, s, clip.speed));
      }
      pieces.add(_SpeedPiece(s, e, seg.speed.clamp(0.25, 4.0).toDouble()));
      if (e > coveredUntil) coveredUntil = e;
    }
    if (coveredUntil < trimmed) {
      pieces.add(_SpeedPiece(coveredUntil, trimmed, clip.speed));
    }
    return pieces.isEmpty
        ? <_SpeedPiece>[_SpeedPiece(0, trimmed, clip.speed)]
        : pieces;
  }

  /// The per-clip filter chain for one clip's preset, scaled by the
  /// project [filterIntensity] and with the global brightness /
  /// contrast / saturation adjustments on top.
  ///
  /// eq-based presets scale smoothly (brightness offset, contrast-1 and
  /// saturation-1 are multiplied by intensity; colortemperature moves
  /// towards neutral 6500 K). Non-eq presets (mono, sepia) cannot be
  /// partially applied with a plain filter, so they apply in full when
  /// intensity >= 0.5 and are skipped below that.
  static String _clipFilter(VideoClip clip, ProjectData project) {
    final preset = FilterPreset.byId(clip.filterId);
    final intensity = project.filterIntensity.clamp(0.0, 1.0).toDouble();
    final parts = <String>[];
    for (final part in preset.ffmpegFilter.split(',')) {
      final p = part.trim();
      if (p.isEmpty) continue;
      if (p.startsWith('eq=')) {
        final params = <String>[];
        for (final kv in p.substring(3).split(':')) {
          final eq = kv.indexOf('=');
          if (eq < 0) continue;
          final key = kv.substring(0, eq);
          final val = double.tryParse(kv.substring(eq + 1)) ?? 1.0;
          double scaled;
          if (key == 'brightness') {
            scaled = val * intensity;
          } else {
            scaled = 1.0 + (val - 1.0) * intensity;
          }
          params.add('$key=${_num(scaled)}');
        }
        if (params.isNotEmpty) parts.add('eq=${params.join(':')}');
      } else if (p.startsWith('colortemperature=temperature=')) {
        final temp = double.tryParse(
                p.substring('colortemperature=temperature='.length)) ??
            6500;
        final scaled = 6500 + (temp - 6500) * intensity;
        parts.add('colortemperature=temperature=${scaled.round()}');
      } else if (p.startsWith('hue=') || p.startsWith('colorchannelmixer')) {
        if (intensity >= 0.5) parts.add(p);
      } else {
        parts.add(p);
      }
    }
    if (project.brightness != 0.0 ||
        project.contrast != 1.0 ||
        project.saturation != 1.0) {
      parts.add(
        'eq=brightness=${_num(project.brightness)}'
        ':contrast=${_num(project.contrast)}'
        ':saturation=${_num(project.saturation)}',
      );
    }
    return parts.join(',');
  }

  /// Rotation / flip chain for the project-level canvas settings.
  /// Applied per clip before the scale+pad so the final canvas size is
  /// exact even for 90°/270° rotations.
  static String _rotateFlip(ProjectData project) {
    final parts = <String>[];
    switch (project.rotation % 360) {
      case 90:
        parts.add('transpose=1'); // clockwise
      case 180:
        parts.add('hflip,vflip');
      case 270:
        parts.add('transpose=2'); // counter-clockwise
    }
    if (project.flipH) parts.add('hflip');
    if (project.flipV) parts.add('vflip');
    return parts.join(',');
  }

  /// xfade transition name for a [TransitionType].
  static String _xfadeName(TransitionType t) {
    switch (t) {
      case TransitionType.fade:
        return 'fade';
      case TransitionType.wipeLeft:
        return 'wipeleft';
      case TransitionType.slideLeft:
        return 'slideleft';
      case TransitionType.dissolve:
        return 'dissolve';
      case TransitionType.circleOpen:
        return 'circleopen';
      case TransitionType.none:
        return 'fade'; // unused — no xfade when transition is none
    }
  }

  // ------------------------------------------------------------------
  // Command builder
  // ------------------------------------------------------------------

  /// Builds the full FFmpeg command (without the output path) for [project].
  ///
  /// [exportWidth]/[exportHeight] are the effective canvas (already
  /// resolved for canvas 'source' by [_export]); [preset] is the x264
  /// preset; [scaleFlags] is the scaler for the canvas scale.
  static _ExportSpec _buildCommand({
    required ProjectData project,
    required List<bool> hasAudio,
    required List<bool> overlayHasAudio,
    required Map<String, String> fontFiles,
    required List<String?> stickerPaths,
    required int exportWidth,
    required int exportHeight,
    String preset = 'veryfast',
    String scaleFlags = 'lanczos',
  }) {
    final clips = project.clips;
    final width = exportWidth;
    final height = exportHeight;
    final fps = project.exportFps > 0 ? project.exportFps : 30;
    final transition = project.transition;
    final useXfade = transition != TransitionType.none && clips.length > 1;

    // Fade length: 0.5s, but never more than half of the shortest clip.
    final shortestMs =
        clips.map((c) => c.outputMs).reduce((a, b) => a < b ? a : b);
    final xfadeMs = useXfade ? math.min(500.0, shortestMs * 0.5) : 0.0;
    final xfadeSec = xfadeMs / 1000;

    final sumOutputMs = clips.fold(0.0, (s, c) => s + c.outputMs);
    var totalMs = sumOutputMs;
    if (useXfade) totalMs -= xfadeMs * (clips.length - 1);
    final totalSec = _sec(totalMs);

    // Pre-fade timeline positions of the clip boundaries, for the
    // xfade timing correction (P0-9): xfade compresses the output
    // timeline by xfadeMs per boundary, so an overlay time that falls
    // after a boundary must be shifted back by that much.
    final boundaries = <double>[];
    var acc = 0.0;
    for (var i = 0; i < clips.length - 1; i++) {
      acc += clips[i].outputMs;
      boundaries.add(acc);
    }

    double adjustMs(double t) {
      var shift = 0.0;
      for (final b in boundaries) {
        if (t >= b) shift += xfadeMs;
      }
      return math.max(0.0, t - shift);
    }

    // ---- inputs -----------------------------------------------------------
    final inputs = StringBuffer();
    for (final clip in clips) {
      inputs.write('-i ${_q(clip.path)} ');
    }
    var nextInput = clips.length;
    final musicInput = project.musicPath != null ? nextInput++ : -1;
    if (project.musicPath != null) {
      inputs.write('-i ${_q(project.musicPath!)} ');
    }
    final voiceoverInput = project.voiceoverPath != null ? nextInput++ : -1;
    if (project.voiceoverPath != null) {
      inputs.write('-i ${_q(project.voiceoverPath!)} ');
    }
    final audioTrackInputs = <int>[];
    for (final track in project.audioTracks) {
      audioTrackInputs.add(nextInput++);
      inputs.write('-i ${_q(track.path)} ');
    }
    // Sticker PNGs are looped so their branch carries frames across
    // its whole visible window (a single PNG frame only has timestamp
    // 0, so the branch trim below would drop it entirely); each branch
    // is trimmed to its own window, so the loop never extends the
    // output past totalMs (and -t caps the output as well).
    final stickerInputs = <int>[];
    for (var i = 0; i < project.stickers.length; i++) {
      if (stickerPaths[i] != null) {
        stickerInputs.add(nextInput++);
        inputs.write(
          '-loop 1 -framerate $fps -t $totalSec -i ${_q(stickerPaths[i]!)} ',
        );
      }
    }
    // Overlay inputs. Video overlays loop forever (-stream_loop -1)
    // so a window longer than the source replays it; the branch below
    // trims the looped stream to the window length. Image overlays
    // are looped stills, like the sticker inputs. Invalid windows
    // (end <= start, endMs 0 == to the end of the timeline) get no
    // input so they cost nothing.
    final overlayInputs = <int?>[];
    for (final overlay in project.overlays) {
      final endMs =
          overlay.endMs > 0 ? overlay.endMs : sumOutputMs.round();
      if (endMs <= overlay.startMs ||
          !File(overlay.path).existsSync()) {
        overlayInputs.add(null);
        continue;
      }
      overlayInputs.add(nextInput++);
      if (overlay.isVideo) {
        inputs.write('-stream_loop -1 -i ${_q(overlay.path)} ');
      } else {
        inputs.write(
          '-loop 1 -framerate $fps -t $totalSec -i ${_q(overlay.path)} ',
        );
      }
    }

    // ---- per-clip chains --------------------------------------------------
    final filter = StringBuffer();
    final rotateFlip = _rotateFlip(project);
    for (var i = 0; i < clips.length; i++) {
      final clip = clips[i];
      final presetFilter = _clipFilter(clip, project);
      final pieces = _speedPieces(clip);
      final outMs = clip.outputMs;

      // Video: one trimmed+speed-adjusted segment per speed piece,
      // then a single post chain (reverse / freeze / filter / rotate /
      // scale+pad to the common canvas / chroma / fps).
      String videoLabel;
      if (pieces.length == 1 && pieces[0].speed == clip.speed) {
        final start = _sec(clip.trimStartMs.toDouble());
        final end = _sec(clip.trimEndMs.toDouble());
        filter.write(
          '[$i:v]trim=start=$start:end=$end,setpts=PTS-STARTPTS,'
          'setpts=PTS/${_num(clip.speed)}[vseg$i];',
        );
        videoLabel = 'vseg$i';
      } else {
        for (var j = 0; j < pieces.length; j++) {
          final piece = pieces[j];
          final start = _sec((clip.trimStartMs + piece.startMs).toDouble());
          final end = _sec((clip.trimStartMs + piece.endMs).toDouble());
          filter.write(
            '[$i:v]trim=start=$start:end=$end,setpts=PTS-STARTPTS,'
            'setpts=PTS/${_num(piece.speed)}[vseg${i}_$j];',
          );
        }
        final labels =
            List.generate(pieces.length, (j) => '[vseg${i}_$j]').join();
        filter.write(
          '$labels concat=n=${pieces.length}:v=1:a=0[vseg$i];',
        );
        videoLabel = 'vseg$i';
      }

      var v = videoLabel;
      if (clip.reverse) {
        filter.write('[$v]reverse[vrev$i];');
        v = 'vrev$i';
      }
      if (clip.freezeMs > 0) {
        // Hold the first frame still for freezeMs at the clip start.
        filter.write(
          '[$v]tpad=start_duration=${_sec(clip.freezeMs.toDouble())}'
          ':start_mode=clone[vfrz$i];',
        );
        v = 'vfrz$i';
      }
      // Filter preset + rotation/flip + scale+pad to the ONE common
      // canvas (P0-1: mixed portrait+landscape clips all land on the
      // same W x H, so concat/xfade inputs always match).
      final postParts = <String>[];
      if (presetFilter.isNotEmpty) postParts.add(presetFilter);
      if (rotateFlip.isNotEmpty) postParts.add(rotateFlip);
      postParts.add(
        'scale=$width:$height:force_original_aspect_ratio=decrease'
        ':flags=$scaleFlags',
      );
      postParts.add('pad=$width:$height:(ow-iw)/2:(oh-ih)/2');
      postParts.add('setsar=1');
      filter.write('[$v]${postParts.join(',')}[vcan$i];');
      v = 'vcan$i';
      if (clip.chromaKey) {
        // Chroma-key alone leaves the keyed area green (the alpha the
        // filter writes is dropped by the later yuv420p conversion), so
        // composite the keyed clip over a black canvas of the same size.
        final chromaHex = (project.chromaColor & 0xFFFFFF)
            .toRadixString(16)
            .padLeft(6, '0');
        filter.write(
          '[$v]format=yuva420p,chromakey=color=0x$chromaHex'
          ':similarity=${_num(project.chromaSimilarity)}'
          ':blend=${_num(project.chromaBlend)}[vck$i];'
          'color=c=black:s=${width}x$height:r=$fps:d=${_sec(outMs)}[vbg$i];'
          '[vbg$i][vck$i]overlay=format=yuv420[vchr$i];',
        );
        v = 'vchr$i';
      }
      filter.write('[$v]fps=$fps,format=yuv420p[v$i];');

      // Audio: same speed pieces, then reverse / freeze delay / volume
      // / fades / resample to a common format (P0-1).
      if (hasAudio[i]) {
        String audioLabel;
        if (pieces.length == 1 && pieces[0].speed == clip.speed) {
          final start = _sec(clip.trimStartMs.toDouble());
          final end = _sec(clip.trimEndMs.toDouble());
          filter.write(
            '[$i:a]atrim=start=$start:end=$end,asetpts=PTS-STARTPTS,'
            '${_atempoChain(clip.speed)}[aseg$i];',
          );
          audioLabel = 'aseg$i';
        } else {
          for (var j = 0; j < pieces.length; j++) {
            final piece = pieces[j];
            final start =
                _sec((clip.trimStartMs + piece.startMs).toDouble());
            final end = _sec((clip.trimStartMs + piece.endMs).toDouble());
            filter.write(
              '[$i:a]atrim=start=$start:end=$end,asetpts=PTS-STARTPTS,'
              '${_atempoChain(piece.speed)}[aseg${i}_$j];',
            );
          }
          final labels =
              List.generate(pieces.length, (j) => '[aseg${i}_$j]').join();
          filter.write(
            '$labels concat=n=${pieces.length}:v=0:a=1[aseg$i];',
          );
          audioLabel = 'aseg$i';
        }
        var a = audioLabel;
        if (clip.reverse) {
          filter.write('[$a]areverse[arev$i];');
          a = 'arev$i';
        }
        final postAudio = StringBuffer();
        if (clip.freezeMs > 0) {
          // Delay the audio by the freeze hold so it stays in sync.
          postAudio.write(
            'adelay=delays=${clip.freezeMs}|${clip.freezeMs},',
          );
        }
        // Per-clip volume / mute + fades.
        final vol = clip.muted ? 0.0 : clip.volume;
        if (vol != 1.0) postAudio.write('volume=${_num(vol)},');
        final fadeIn = math.min(clip.fadeInMs.toDouble(), outMs / 2);
        final fadeOut = math.min(clip.fadeOutMs.toDouble(), outMs / 2);
        if (fadeIn > 0) {
          postAudio.write(
            'afade=t=in:st=0:d=${_sec(fadeIn)},',
          );
        }
        if (fadeOut > 0) {
          postAudio.write(
            'afade=t=out:st=${_sec(outMs - fadeOut)}:d=${_sec(fadeOut)},',
          );
        }
        postAudio.write('aresample=44100,aformat=channel_layouts=stereo');
        filter.write('[$a]${postAudio}[a$i];');
      } else {
        // Silent audio of the same length so concat/xfade always has
        // audio, resampled to the common format (P0-1).
        filter.write(
          'anullsrc=r=44100:cl=stereo,atrim=0:${_sec(outMs)},'
          'asetpts=PTS-STARTPTS,aresample=44100,'
          'aformat=channel_layouts=stereo[a$i];',
        );
      }
    }

    // ---- join clips -------------------------------------------------------
    String videoOut;
    String audioOut;
    if (clips.length == 1) {
      videoOut = 'v0';
      audioOut = 'a0';
    } else if (!useXfade) {
      final vLabels = List.generate(clips.length, (i) => '[v$i]').join();
      final aLabels = List.generate(clips.length, (i) => '[a$i]').join();
      filter.write('$vLabels concat=n=${clips.length}:v=1:a=0[vcat];');
      filter.write('$aLabels concat=n=${clips.length}:v=0:a=1[acat];');
      videoOut = 'vcat';
      audioOut = 'acat';
    } else {
      var currentV = 'v0';
      var currentA = 'a0';
      var offsetSec = clips[0].outputMs / 1000 - xfadeSec;
      for (var i = 1; i < clips.length; i++) {
        final nextV = 'x$i';
        final nextA = 'ax$i';
        filter.write(
          '[$currentV][v$i]xfade=transition=${_xfadeName(transition)}'
          ':duration=$xfadeSec'
          ':offset=${offsetSec.toStringAsFixed(3)}[$nextV];',
        );
        filter.write(
          '[$currentA][a$i]acrossfade=d=$xfadeSec[$nextA];',
        );
        currentV = nextV;
        currentA = nextA;
        offsetSec += clips[i].outputMs / 1000 - xfadeSec;
      }
      videoOut = currentV;
      audioOut = currentA;
    }

    // ---- text overlays (burned in with drawtext) -------------------------
    // drawtext x/y are centre-anchored (see the class doc): the preview
    // uses the same anchor, so what is dragged to is what is exported.
    for (var t = 0; t < project.texts.length; t++) {
      final text = project.texts[t];
      final startMs = adjustMs(math.max(0, text.startMs).toDouble());
      final endMs = adjustMs(
        (text.endMs > 0 ? text.endMs : sumOutputMs).toDouble(),
      );
      if (endMs <= startMs) continue;
      final start = _sec(startMs);
      final end = _sec(endMs);
      final u = '(t-$start)';
      final baseSize = math.max(
        24.0,
        text.fontSize * height / 1080.0,
      );

      // Position: keyframes interpolate, animations offset, else static.
      var xExpr =
          _keyframeExpr(text.keyframes, (k) => k.x, text.x, u) ??
              _num(text.x);
      var yExpr =
          _keyframeExpr(text.keyframes, (k) => k.y, text.y, u) ??
              _num(text.y);
      if (text.animation == 'slideLeft') {
        xExpr = '$xExpr+if(lt($u,0.5),0.2*(1-$u/0.5),0)';
      } else if (text.animation == 'slideUp') {
        yExpr = '$yExpr+if(lt($u,0.5),0.15*(1-$u/0.5),0)';
      }

      // Size: keyframe scale and the 'pop' animation multiply the base.
      final scaleExpr =
          _keyframeExpr(text.keyframes, (k) => k.scale, 1.0, u);
      var sizeExpr = _num(baseSize);
      if (text.animation == 'pop') {
        sizeExpr += '*(if(lt($u,0.3),0.6+0.4*$u/0.3,1))';
      }
      if (scaleExpr != null) sizeExpr += '*($scaleExpr)';

      // Opacity: 'fade' and 'typewriter' fade in over 0.5 s; keyframe
      // opacity interpolates. ('typewriter' cannot reveal text letter
      // by letter with drawtext, so it renders as a fade-in.)
      String? alphaExpr;
      if (text.animation == 'fade' || text.animation == 'typewriter') {
        alphaExpr = 'if(lt($u,0.5),$u/0.5,1)';
      }
      final opacityExpr =
          _keyframeExpr(text.keyframes, (k) => k.opacity, 1.0, u);
      if (opacityExpr != null) {
        alphaExpr =
            alphaExpr == null ? '($opacityExpr)' : '($alphaExpr)*($opacityExpr)';
      }

      final fontFile = fontFiles[text.fontFamily] ??
          fontFiles['Roboto'] ??
          fontFiles.values.first;
      final hex = text.color
          .toRadixString(16)
          .padLeft(8, '0')
          .substring(2); // drop alpha
      final next = 'vt$t';
      filter.write(
        '[$videoOut]drawtext=fontfile=${_q(fontFile)}'
        ":text='${_escapeDrawText(text.text)}'"
        ":fontsize='$sizeExpr':fontcolor=0x$hex:borderw=2:bordercolor=black@0.6"
        ":x='w*($xExpr)-text_w/2':y='h*($yExpr)-text_h/2'",
      );
      if (alphaExpr != null) {
        filter.write(":alpha='$alphaExpr'");
      }
      filter.write(":enable='between(t,$start,$end)'[$next];");
      videoOut = next;
    }

    // ---- stickers ---------------------------------------------------------
    // The sticker branch is trimmed to its own visible window (in global
    // timeline seconds) so the looped input never outlives the main
    // stream. Position keyframes animate through the overlay x/y
    // expressions (evaluated per frame on the main stream). Scale and
    // opacity keyframes are applied statically at their FIRST keyframe
    // value: a scale/opacity filter on a still-image branch is only
    // evaluated once by FFmpeg, so animating them there is not possible
    // without re-rendering the PNG per frame.
    var stickerIdx = 0;
    for (var i = 0; i < project.stickers.length; i++) {
      if (stickerPaths[i] == null) continue;
      final sticker = project.stickers[i];
      final input = stickerInputs[stickerIdx++];
      final startMs = adjustMs(math.max(0, sticker.startMs).toDouble());
      final endMs = adjustMs(
        (sticker.endMs > 0 ? sticker.endMs : sumOutputMs).toDouble(),
      );
      if (endMs <= startMs) continue;
      final start = _sec(startMs);
      final end = _sec(endMs);
      final u = '(t-$start)';

      final xExpr =
          _keyframeExpr(sticker.keyframes, (k) => k.x, sticker.x, u) ??
              _num(sticker.x);
      final yExpr =
          _keyframeExpr(sticker.keyframes, (k) => k.y, sticker.y, u) ??
              _num(sticker.y);

      double? firstScale;
      for (final k in sticker.keyframes) {
        if (k.scale != null) {
          firstScale = k.scale;
          break;
        }
      }
      double? firstOpacity;
      for (final k in sticker.keyframes) {
        if (k.opacity != null) {
          firstOpacity = k.opacity;
          break;
        }
      }
      final branch = StringBuffer('[$input:v]');
      if (firstOpacity != null && firstOpacity < 1.0) {
        branch.write(
          'format=rgba,colorchannelmixer=aa=${_num(firstOpacity.clamp(0.0, 1.0).toDouble())},',
        );
      }
      if (firstScale != null && (firstScale - 1.0).abs() > 0.01) {
        final f = firstScale.clamp(0.1, 4.0).toDouble();
        branch.write(
          'scale=w=\'trunc(iw*${_num(f)}/2)*2\':'
          'h=\'trunc(ih*${_num(f)}/2)*2\',',
        );
      }
      branch.write(
        'trim=start=$start:end=$end,setpts=PTS-STARTPTS,format=rgba[st$i];',
      );
      filter.write(branch.toString());

      final next = 'vs$i';
      filter.write(
        '[$videoOut][st$i]overlay='
        "x='W*($xExpr)-w/2':y='H*($yExpr)-h/2'"
        ":enable='between(t,$start,$end)'[$next];",
      );
      videoOut = next;
    }
    // ---- overlays (video / image PIP) ---------------------------------
    // Composited AFTER text and stickers, before the final format.
    // Times use the same xfade-adjusted [adjustMs] as text/stickers.
    // Centre-anchored like the preview: x='W*<x>-w/2'. Width is
    // widthFrac x canvas width (even); height follows the overlay's
    // own aspect (h=-2). Video overlays play from source 0 at the
    // window start: the looped input is trimmed to the window length
    // and shifted with setpts so its timestamps line up with the main
    // timeline (verified against FFmpeg 8.1.2: a 2 s source in a 3 s
    // window starting at t=2 plays red,green,red — i.e. it loops —
    // and is absent outside the window). Image overlays follow the
    // sticker pattern (trim to the window, setpts to 0).
    // Audio: a video overlay's audio is trimmed to the same window,
    // delayed to the window start and mixed in below (see the amix
    // section); the looped input makes it loop with the picture.
    final overlayAudioLabels = <String>[];
    for (var i = 0; i < project.overlays.length; i++) {
      final input = overlayInputs[i];
      if (input == null) continue;
      final overlay = project.overlays[i];
      final startMs = adjustMs(math.max(0, overlay.startMs).toDouble());
      final endMs = adjustMs(
        (overlay.endMs > 0 ? overlay.endMs : sumOutputMs).toDouble(),
      );
      if (endMs <= startMs) continue;
      final start = _sec(startMs);
      final end = _sec(endMs);
      final windowSec = _sec(endMs - startMs);
      final targetW =
          math.max(2, (width * overlay.widthFrac / 2).round() * 2);
      if (overlay.isVideo) {
        filter.write(
          '[$input:v]scale=w=$targetW:h=-2,'
          'trim=start=0:end=$windowSec,'
          'setpts=PTS-STARTPTS+$start/TB,format=yuva420p[ov$i];',
        );
      } else {
        filter.write(
          '[$input:v]scale=w=$targetW:h=-2,'
          'trim=start=$start:end=$end,setpts=PTS-STARTPTS,'
          'format=rgba[ov$i];',
        );
      }
      final next = 'vo$i';
      filter.write(
        "[$videoOut][ov$i]overlay="
        "x='W*(${_num(overlay.x)})-w/2':y='H*(${_num(overlay.y)})-h/2'"
        ":enable='between(t,$start,$end)'[$next];",
      );
      videoOut = next;
      if (overlay.isVideo &&
          i < overlayHasAudio.length &&
          overlayHasAudio[i]) {
        final delayMs = startMs.round();
        filter.write(
          '[$input:a]atrim=start=0:end=$windowSec,'
          'asetpts=PTS-STARTPTS,'
          'adelay=delays=$delayMs|$delayMs,'
          'volume=${_num(overlay.volume)},'
          'aresample=44100,aformat=channel_layouts=stereo[ox$i];',
        );
        overlayAudioLabels.add('ox$i');
      }
    }
    filter.write('[$videoOut]format=yuv420p[vout];');

    // ---- audio: music / voiceover / extra tracks mix --------------------
    String? finalAudio = audioOut;
    final extraLabels = <String>[];
    if (musicInput >= 0) {
      final chain = StringBuffer('[$musicInput:a]');
      if (project.musicTrimStartMs > 0) {
        chain.write('atrim=start=${_sec(project.musicTrimStartMs.toDouble())},');
      }
      chain.write('asetpts=PTS-STARTPTS,');
      if (project.musicOffsetMs > 0) {
        chain.write(
          'adelay=delays=${project.musicOffsetMs}|${project.musicOffsetMs},',
        );
      }
      chain.write(
        'volume=${_num(project.musicVolume)},'
        'aresample=44100,aformat=channel_layouts=stereo[mx];',
      );
      filter.write(chain.toString());
      extraLabels.add('mx');
    }
    if (voiceoverInput >= 0) {
      filter.write(
        '[$voiceoverInput:a]asetpts=PTS-STARTPTS,'
        'volume=${_num(project.voiceoverVolume)},'
        'aresample=44100,aformat=channel_layouts=stereo[vx];',
      );
      extraLabels.add('vx');
    }
    for (var j = 0; j < project.audioTracks.length; j++) {
      final track = project.audioTracks[j];
      final input = audioTrackInputs[j];
      final chain = StringBuffer('[$input:a]');
      if (track.trimStartMs > 0 || track.trimEndMs > 0) {
        chain.write('atrim=start=${_sec(track.trimStartMs.toDouble())}');
        if (track.trimEndMs > 0) {
          chain.write(':end=${_sec(track.trimEndMs.toDouble())}');
        }
        chain.write(',');
      }
      chain.write('asetpts=PTS-STARTPTS,');
      if (track.startMs > 0) {
        chain.write('adelay=delays=${track.startMs}|${track.startMs},');
      }
      chain.write(
        'volume=${_num(track.volume)},'
        'aresample=44100,aformat=channel_layouts=stereo[ax$j];',
      );
      filter.write(chain.toString());
      extraLabels.add('ax$j');
    }
    // Overlay video audio (trimmed + delayed branches built above).
    extraLabels.addAll(overlayAudioLabels);
    final hasAnyRealAudio = hasAudio.any((h) => h) ||
        musicInput >= 0 ||
        voiceoverInput >= 0 ||
        project.audioTracks.isNotEmpty ||
        overlayAudioLabels.isNotEmpty;
    if (!hasAnyRealAudio) {
      finalAudio = null;
    } else if (extraLabels.isNotEmpty) {
      final mixLabels =
          ['[$audioOut]', ...extraLabels.map((l) => '[$l]')].join();
      filter.write(
        '$mixLabels amix=inputs=${extraLabels.length + 1}'
        ':duration=first:dropout_transition=0:normalize=0[aout];',
      );
      finalAudio = 'aout';
    }

    // ---- assemble ---------------------------------------------------------
    final command = StringBuffer();
    command.write(inputs.toString());
    command.write('-filter_complex "${_escapeFilterComplex(filter.toString())}" ');
    command.write('-map "[vout]" ');
    if (finalAudio != null) {
      command.write('-map "[$finalAudio]" -c:a aac -b:a 128k ');
    } else {
      command.write('-an ');
    }
    if (project.exportBitrateKbps > 0) {
      final kbps = project.exportBitrateKbps;
      command.write(
        // -threads 4: the target phone is a low-end octa-core Unisoc
        // (2 fast + 6 efficiency cores). Four encoder threads keep the
        // render parallel enough for 1080p x264 while leaving cores for
        // the UI, FFmpegKit callbacks and Android itself, and cap the
        // frame-buffer memory the big filter graph holds per thread.
        '-threads 4 -c:v libx264 -preset $preset -b:v ${kbps}k '
        '-maxrate ${kbps}k -bufsize ${kbps * 2}k ',
      );
    } else {
      command.write('-threads 4 -c:v libx264 -preset $preset -crf 23 ');
    }
    // -r: output frame rate. -t: cap the output at the expected length
    // so no input (e.g. a looped sticker) can extend the export.
    command.write('-r $fps -movflags +faststart -t $totalSec ');

    return _ExportSpec(command: command.toString(), totalMs: totalMs);
  }

  /// The filter_complex script is wrapped in double quotes on the command
  /// line, so double quotes inside it must be escaped.
  static String _escapeFilterComplex(String script) =>
      script.replaceAll('"', '\\"');
}

class _Point {
  _Point(this.t, this.v);

  double t;
  double v;
}

/// One piece of a speed curve: trimmed-clip source ms [startMs, endMs)
/// played at [speed].
class _SpeedPiece {
  _SpeedPiece(this.startMs, this.endMs, this.speed);

  final int startMs;
  final int endMs;
  final double speed;
}

class _ExportSpec {
  _ExportSpec({required this.command, required this.totalMs});

  final String command;
  final double totalMs;
}
