import '../models/project.dart';
import 'ffmpeg_service.dart';

/// Per-clip waveform images for the timeline.
///
/// The editor asks for one waveform per clip (via [FfmpegService.makeWaveform]
/// — the same extraction the single-clip strip used) and the timeline maps
/// taps to the clip under the finger. A clip whose audio cannot be rendered
/// (silent video, or FFmpeg failure) gets a null entry and the timeline
/// draws a flat line for it instead of a misleading stretched waveform.
class WaveformService {
  WaveformService._();

  /// Waveform image path for one clip, or null when it cannot be rendered.
  static Future<String?> waveformForClip(VideoClip clip) async {
    try {
      return await FfmpegService.makeWaveform(clip.path);
    } catch (_) {
      return null;
    }
  }

  /// Waveform image paths keyed by clip index. Never throws: failures
  /// become null entries (flat line in the UI).
  static Future<Map<int, String?>> waveformsFor(ProjectData project) async {
    final result = <int, String?>{};
    for (var i = 0; i < project.clips.length; i++) {
      result[i] = await waveformForClip(project.clips[i]);
    }
    return result;
  }
}
