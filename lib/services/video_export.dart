import 'dart:io';
import 'dart:math' as math;

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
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
/// per-clip trim -> speed -> filter -> scale to export height -> 30fps,
/// then either concat or xfade/acrossfade between clips, then text overlays
/// (drawtext), stickers (overlay of rendered PNGs) and the music mix (amix).
/// Output is H.264 (libx264) + AAC, up to 1080p, with +faststart so the
/// file plays immediately in the Gallery.
class VideoExporter {
  /// Runs the export. [onProgress] gets 0.0 - 1.0. Returns the exported
  /// file. Throws [ExportException] on failure.
  static Future<File> export(
    ProjectData project, {
    required void Function(double progress) onProgress,
    void Function(String warning)? onWarning,
  }) async {
    if (project.clips.isEmpty) {
      throw ExportException('Add a video clip before exporting.');
    }
    final warnings = <String>[];

    // Probe which clips actually have an audio stream.
    final hasAudio = <bool>[];
    for (final clip in project.clips) {
      hasAudio.add(await FfmpegService.hasAudio(clip.path));
    }

    final fontFile = await FfmpegService.findSystemFont();
    if (fontFile == null && project.texts.isNotEmpty) {
      warnings.add('No system font found — text overlays were skipped.');
    }

    // Render sticker PNGs up front (FFmpeg cannot draw colour emoji).
    final stickerPaths = <String?>[];
    for (final sticker in project.stickers) {
      final sizePx = math.max(
        24.0,
        sticker.size * project.exportHeight / 1080.0,
      );
      stickerPaths.add(
        await StickerRenderer.renderEmoji(sticker.emoji, sizePx),
      );
    }

    final spec = _buildCommand(
      project: project,
      hasAudio: hasAudio,
      fontFile: fontFile,
      stickerPaths: stickerPaths,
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
        if (logs.length > 40) logs.removeAt(0);
      },
      (stats) {
        final time = stats.getTime();
        if (time > 0 && spec.totalMs > 0) {
          onProgress((time / spec.totalMs).clamp(0.0, 1.0));
        }
      },
    );
    final rc = await session.getReturnCode();
    if (!ReturnCode.isSuccess(rc)) {
      throw ExportException(
        'Export failed (code ${rc?.getValue()}). Please try again.',
        logs.join('\n'),
      );
    }

    // executeAsync returns after the session finishes; check the result
    // with a fresh look at the output file.
    final outFile = File(outPath);
    if (!await outFile.exists() || await outFile.length() == 0) {
      throw ExportException(
        'Export failed. Please try again.',
        logs.join('\n'),
      );
    }
    for (final w in warnings) {
      onWarning?.call(w);
    }
    onProgress(1.0);
    return outFile;
  }

  static String _q(String path) => "'${path.replaceAll("'", "'\\''")}'";

  static String _sec(double ms) => (ms / 1000).toStringAsFixed(3);

  /// Escapes free text for FFmpeg's drawtext filter.
  static String _escapeDrawText(String text) => text
      .replaceAll('\\', '\\\\')
      .replaceAll("'", "\\'")
      .replaceAll(':', '\\:')
      .replaceAll('%', '\\%')
      .replaceAll('\n', ' ');

  /// Builds the full FFmpeg command (without the output path) for [project].
  static _ExportSpec _buildCommand({
    required ProjectData project,
    required List<bool> hasAudio,
    required String? fontFile,
    required List<String?> stickerPaths,
  }) {
    final clips = project.clips;
    final height = project.exportHeight;
    final useFade =
        project.transition == TransitionType.fade && clips.length > 1;

    // Fade length: 0.5s, but never more than half of the shortest clip.
    final shortestMs =
        clips.map((c) => c.outputMs).reduce((a, b) => a < b ? a : b);
    final xfadeMs = useFade ? math.min(500.0, shortestMs * 0.5) : 0.0;
    final xfadeSec = xfadeMs / 1000;

    var totalMs = clips.fold(0.0, (s, c) => s + c.outputMs);
    if (useFade) totalMs -= xfadeMs * (clips.length - 1);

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
    final stickerInputs = <int>[];
    for (var i = 0; i < project.stickers.length; i++) {
      if (stickerPaths[i] != null) {
        stickerInputs.add(nextInput++);
        inputs.write('-i ${_q(stickerPaths[i]!)} ');
      }
    }

    // ---- per-clip chains --------------------------------------------------
    final filter = StringBuffer();
    for (var i = 0; i < clips.length; i++) {
      final clip = clips[i];
      final start = _sec(clip.trimStartMs.toDouble());
      final end = _sec(clip.trimEndMs.toDouble());
      final preset = FilterPreset.byId(clip.filterId);
      final eq = preset.ffmpegFilter.isEmpty ? '' : ',${preset.ffmpegFilter}';
      filter.write(
        '[$i:v]trim=start=$start:end=$end,setpts=PTS-STARTPTS,'
        'setpts=PTS/${clip.speed}$eq,'
        'scale=-2:$height:flags=lanczos,fps=30,format=yuv420p[v$i];',
      );
      if (hasAudio[i]) {
        filter.write(
          '[$i:a]atrim=start=$start:end=$end,asetpts=PTS-STARTPTS,'
          'atempo=${clip.speed}[a$i];',
        );
      } else {
        // Silent audio of the same length so concat/xfade always has audio.
        filter.write(
          'anullsrc=r=44100:cl=stereo,atrim=0:${_sec(clip.outputMs)},'
          'asetpts=PTS-STARTPTS[a$i];',
        );
      }
    }

    // ---- join clips -------------------------------------------------------
    String videoOut;
    String audioOut;
    if (clips.length == 1) {
      videoOut = 'v0';
      audioOut = 'a0';
    } else if (!useFade) {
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
          '[$currentV][v$i]xfade=transition=fade:duration=$xfadeSec'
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
    if (fontFile != null) {
      for (var t = 0; t < project.texts.length; t++) {
        final text = project.texts[t];
        final start = _sec(math.max(0, text.startMs).toDouble());
        final end = _sec(
          (text.endMs > 0 ? text.endMs : totalMs).toDouble(),
        );
        final size = math.max(
          24.0,
          text.fontSize * height / 1080.0,
        ).round();
        final hex = text.color
            .toRadixString(16)
            .padLeft(8, '0')
            .substring(2); // drop alpha
        final next = 'vt$t';
        filter.write(
          '[$videoOut]drawtext=fontfile=${_q(fontFile)}'
          ":text='${_escapeDrawText(text.text)}'"
          ':fontsize=$size:fontcolor=0x$hex:borderw=2:bordercolor=black@0.6'
          ':x=(w-text_w)*${text.x}:y=(h-text_h)*${text.y}'
          ":enable='between(t,$start,$end)'[$next];",
        );
        videoOut = next;
      }
    }

    // ---- stickers ---------------------------------------------------------
    var stickerIdx = 0;
    for (var i = 0; i < project.stickers.length; i++) {
      if (stickerPaths[i] == null) continue;
      final sticker = project.stickers[i];
      final input = stickerInputs[stickerIdx++];
      final start = _sec(math.max(0, sticker.startMs).toDouble());
      final end = _sec(
        (sticker.endMs > 0 ? sticker.endMs : totalMs).toDouble(),
      );
      final next = 'vs$i';
      filter.write(
        '[$videoOut][$input:v]overlay='
        "x='(W-w)*${sticker.x}':y='(H-h)*${sticker.y}'"
        ":enable='between(t,$start,$end)'[$next];",
      );
      videoOut = next;
    }
    filter.write('[$videoOut]format=yuv420p[vout];');

    // ---- audio: music mix -------------------------------------------------
    String? finalAudio = audioOut;
    final anyAudio = hasAudio.any((h) => h) || musicInput >= 0;
    if (musicInput >= 0) {
      final totalSec = _sec(totalMs);
      if (hasAudio.any((h) => h)) {
        filter.write(
          '[$musicInput:a]atrim=0:$totalSec,asetpts=PTS-STARTPTS,'
          'volume=${project.musicVolume}[mx];',
        );
        filter.write(
          '[$audioOut][mx]amix=inputs=2:duration=first:'
          'dropout_transition=0:normalize=0[aout];',
        );
        finalAudio = 'aout';
      } else {
        filter.write(
          '[$musicInput:a]atrim=0:$totalSec,asetpts=PTS-STARTPTS[aout];',
        );
        finalAudio = 'aout';
      }
    } else if (!anyAudio) {
      finalAudio = null;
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
    command.write(
      '-c:v libx264 -preset veryfast -crf 23 -r 30 '
      '-movflags +faststart ',
    );

    return _ExportSpec(command: command.toString(), totalMs: totalMs);
  }

  /// The filter_complex script is wrapped in double quotes on the command
  /// line, so double quotes inside it must be escaped.
  static String _escapeFilterComplex(String script) =>
      script.replaceAll('"', '\\"');
}

class _ExportSpec {
  _ExportSpec({required this.command, required this.totalMs});

  final String command;
  final double totalMs;
}
