import 'dart:convert';
import 'dart:io';

/// A keyframe for animating a text overlay or sticker over time.
///
/// [timeMs] is the offset in milliseconds from the start of the overlay
/// (i.e. from its [TextOverlay.startMs] / [StickerItem.startMs] on the
/// global timeline), NOT an absolute timeline time. Any field left null
/// keeps the overlay's base value for that property. Export linearly
/// interpolates between neighbouring keyframes; fewer than 2 keyframes
/// means the overlay is static.
class Keyframe {
  Keyframe({required this.timeMs, this.x, this.y, this.scale, this.opacity});

  final int timeMs;
  final double? x;
  final double? y;
  final double? scale;
  final double? opacity;

  Map<String, dynamic> toJson() => {
        'timeMs': timeMs,
        'x': x,
        'y': y,
        'scale': scale,
        'opacity': opacity,
      };

  factory Keyframe.fromJson(Map<String, dynamic> json) => Keyframe(
        timeMs: json['timeMs'] as int? ?? 0,
        x: (json['x'] as num?)?.toDouble(),
        y: (json['y'] as num?)?.toDouble(),
        scale: (json['scale'] as num?)?.toDouble(),
        opacity: (json['opacity'] as num?)?.toDouble(),
      );
}

/// One segment of a clip played at a different speed (speed curve /
/// velocity edit). [startMs] / [endMs] are within the TRIMMED clip
/// (0 == clip.trimStartMs), and [speed] is 0.25 - 4.0. Segments must not
/// overlap; any part of the trimmed clip not covered by a segment plays
/// at the clip's plain [VideoClip.speed].
class SpeedSegment {
  SpeedSegment({
    required this.startMs,
    required this.endMs,
    required this.speed,
  });

  final int startMs;
  final int endMs;
  final double speed;

  Map<String, dynamic> toJson() => {
        'startMs': startMs,
        'endMs': endMs,
        'speed': speed,
      };

  factory SpeedSegment.fromJson(Map<String, dynamic> json) => SpeedSegment(
        startMs: json['startMs'] as int? ?? 0,
        endMs: json['endMs'] as int? ?? 0,
        speed: (json['speed'] as num?)?.toDouble() ?? 1.0,
      );
}

/// An extra audio track mixed under the video (sound effect, second music
/// track, ...). [startMs] is where it starts on the global timeline;
/// [trimStartMs] / [trimEndMs] trim inside the audio file (0 end == whole
/// file). The project's music track and voiceover are separate fields on
/// [ProjectData]; this list is for anything else.
class AudioTrack {
  AudioTrack({
    required this.path,
    this.startMs = 0,
    this.volume = 1.0,
    this.trimStartMs = 0,
    this.trimEndMs = 0,
  });

  final String path;
  int startMs;
  double volume;
  int trimStartMs;
  int trimEndMs;

  Map<String, dynamic> toJson() => {
        'path': path,
        'startMs': startMs,
        'volume': volume,
        'trimStartMs': trimStartMs,
        'trimEndMs': trimEndMs,
      };

  factory AudioTrack.fromJson(Map<String, dynamic> json) => AudioTrack(
        path: json['path'] as String? ?? '',
        startMs: json['startMs'] as int? ?? 0,
        volume: (json['volume'] as num?)?.toDouble() ?? 1.0,
        trimStartMs: json['trimStartMs'] as int? ?? 0,
        trimEndMs: json['trimEndMs'] as int? ?? 0,
      );
}

/// A single video clip on the timeline.
///
/// [path] is the source video file. [trimStartMs] / [trimEndMs] are the
/// in/out points inside the source video (milliseconds). [speed] is the
/// playback speed (0.5 - 2.0). [filterId] names one of the presets in
/// [FilterPreset] — 'none' means no filter.
class VideoClip {
  VideoClip({
    required this.path,
    required this.durationMs,
    this.trimStartMs = 0,
    int? trimEndMs,
    this.speed = 1.0,
    this.filterId = 'none',
    this.thumbnailPath,
    this.volume = 1.0,
    this.muted = false,
    this.fadeInMs = 0,
    this.fadeOutMs = 0,
    this.reverse = false,
    this.freezeMs = 0,
    this.chromaKey = false,
    this.speedSegments = const <SpeedSegment>[],
  }) : trimEndMs = trimEndMs ?? durationMs;

  final String path;
  final int durationMs;
  int trimStartMs;
  int trimEndMs;
  double speed;
  String filterId;
  String? thumbnailPath;

  /// Per-clip audio level (0.0 - 1.0+). Ignored when [muted] is true.
  double volume;

  /// When true the clip's own audio is silenced.
  bool muted;

  /// Audio fade-in / fade-out lengths in milliseconds (0 == no fade).
  int fadeInMs;
  int fadeOutMs;

  /// When true the clip plays backwards (video `reverse` + audio
  /// `areverse`).
  bool reverse;

  /// Hold the first frame still for this long at the start of the clip.
  /// The clip's audio is delayed by the same amount.
  int freezeMs;

  /// When true, the project's chroma-key colour is keyed out of this
  /// clip (see [ProjectData.chromaColor] / [ProjectData.chromaSimilarity]
  /// / [ProjectData.chromaBlend]).
  bool chromaKey;

  /// Per-segment speeds (speed curve). Empty means the whole clip plays
  /// at [speed].
  List<SpeedSegment> speedSegments;

  /// Length of the trimmed clip in milliseconds, before any speed change.
  int get trimmedMs => trimEndMs - trimStartMs;

  /// Length of the clip after trimming, speed changes and the freeze
  /// hold. This is the clip's length on the export timeline.
  double get outputMs {
    var total = 0.0;
    if (speedSegments.isEmpty) {
      total = trimmedMs / speed;
    } else {
      final segs = List<SpeedSegment>.of(speedSegments)
        ..sort((a, b) => a.startMs.compareTo(b.startMs));
      var coveredUntil = 0;
      for (final seg in segs) {
        final s = seg.startMs < 0
            ? 0
            : (seg.startMs > trimmedMs ? trimmedMs : seg.startMs);
        final e = seg.endMs < 0
            ? 0
            : (seg.endMs > trimmedMs ? trimmedMs : seg.endMs);
        if (e <= s) continue;
        // Any gap before this segment plays at the plain clip speed.
        if (s > coveredUntil) {
          total += (s - coveredUntil) / speed;
        }
        final sp = seg.speed.clamp(0.25, 4.0).toDouble();
        total += (e - s) / sp;
        if (e > coveredUntil) coveredUntil = e;
      }
      if (coveredUntil < trimmedMs) {
        total += (trimmedMs - coveredUntil) / speed;
      }
    }
    return total + freezeMs;
  }

  /// Source offset (ms inside the trimmed clip, 0 == [trimStartMs]) that
  /// plays at [outMs] ms of output (post-speed, post-freeze) time.
  /// Walks the speed segments exactly like [outputMs] does: gaps play at
  /// [speed], and the first [freezeMs] of output is the frozen first
  /// frame (source 0). Inverse of [outputMsAtSource].
  double sourceMsAtOutput(double outMs) {
    var o = outMs - freezeMs;
    if (o <= 0) return 0;
    if (speedSegments.isEmpty) {
      return (o * speed).clamp(0.0, trimmedMs.toDouble());
    }
    final segs = List<SpeedSegment>.of(speedSegments)
      ..sort((a, b) => a.startMs.compareTo(b.startMs));
    var coveredUntil = 0;
    var outAcc = 0.0;
    for (final seg in segs) {
      final s = seg.startMs.clamp(0, trimmedMs);
      final e = seg.endMs.clamp(0, trimmedMs);
      if (e <= s) continue;
      if (s > coveredUntil) {
        final gapOut = (s - coveredUntil) / speed;
        if (o < outAcc + gapOut) {
          return coveredUntil + (o - outAcc) * speed;
        }
        outAcc += gapOut;
      }
      final sp = seg.speed.clamp(0.25, 4.0).toDouble();
      final segOut = (e - s) / sp;
      if (o < outAcc + segOut) return s + (o - outAcc) * sp;
      outAcc += segOut;
      if (e > coveredUntil) coveredUntil = e;
    }
    if (coveredUntil < trimmedMs) {
      return (coveredUntil + (o - outAcc) * speed)
          .clamp(0.0, trimmedMs.toDouble());
    }
    return trimmedMs.toDouble();
  }

  /// Output (post-speed, post-freeze) ms at which source offset [srcMs]
  /// (ms inside the trimmed clip) plays. Inverse of [sourceMsAtOutput].
  double outputMsAtSource(int srcMs) {
    final s = srcMs.clamp(0, trimmedMs);
    if (speedSegments.isEmpty) return freezeMs + s / speed;
    final segs = List<SpeedSegment>.of(speedSegments)
      ..sort((a, b) => a.startMs.compareTo(b.startMs));
    var coveredUntil = 0;
    var outAcc = 0.0;
    for (final seg in segs) {
      final ss = seg.startMs.clamp(0, trimmedMs);
      final ee = seg.endMs.clamp(0, trimmedMs);
      if (ee <= ss) continue;
      if (ss > coveredUntil) {
        final gap = ss - coveredUntil;
        if (s <= ss) {
          return freezeMs + outAcc + (s - coveredUntil) / speed;
        }
        outAcc += gap / speed;
      }
      final sp = seg.speed.clamp(0.25, 4.0).toDouble();
      if (s <= ee) return freezeMs + outAcc + (s - ss) / sp;
      outAcc += (ee - ss) / sp;
      if (ee > coveredUntil) coveredUntil = ee;
    }
    if (coveredUntil < trimmedMs) {
      return freezeMs + outAcc + (s - coveredUntil) / speed;
    }
    return freezeMs + outAcc;
  }

  Map<String, dynamic> toJson() => {
        'path': path,
        'durationMs': durationMs,
        'trimStartMs': trimStartMs,
        'trimEndMs': trimEndMs,
        'speed': speed,
        'filterId': filterId,
        'thumbnailPath': thumbnailPath,
        'volume': volume,
        'muted': muted,
        'fadeInMs': fadeInMs,
        'fadeOutMs': fadeOutMs,
        'reverse': reverse,
        'freezeMs': freezeMs,
        'chromaKey': chromaKey,
        'speedSegments': speedSegments.map((s) => s.toJson()).toList(),
      };

  factory VideoClip.fromJson(Map<String, dynamic> json) => VideoClip(
        path: json['path'] as String,
        durationMs: json['durationMs'] as int,
        trimStartMs: json['trimStartMs'] as int? ?? 0,
        trimEndMs: json['trimEndMs'] as int?,
        speed: (json['speed'] as num?)?.toDouble() ?? 1.0,
        filterId: json['filterId'] as String? ?? 'none',
        thumbnailPath: json['thumbnailPath'] as String?,
        volume: (json['volume'] as num?)?.toDouble() ?? 1.0,
        muted: json['muted'] as bool? ?? false,
        fadeInMs: json['fadeInMs'] as int? ?? 0,
        fadeOutMs: json['fadeOutMs'] as int? ?? 0,
        reverse: json['reverse'] as bool? ?? false,
        freezeMs: json['freezeMs'] as int? ?? 0,
        chromaKey: json['chromaKey'] as bool? ?? false,
        speedSegments: (json['speedSegments'] as List<dynamic>? ?? [])
            .map((e) => SpeedSegment.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

/// Text drawn on top of the video. [x] / [y] are the CENTRE of the text
/// as fractions (0.0 - 1.0) of the frame — the same anchor the export
/// uses (`x='w*<x>-text_w/2'`). Times are on the global timeline.
class TextOverlay {
  TextOverlay({
    required this.text,
    this.x = 0.5,
    this.y = 0.12,
    this.fontSize = 48,
    this.color = 0xFFFFFFFF,
    this.startMs = 0,
    this.endMs = 0,
    this.fontFamily = 'Roboto',
    this.animation = 'none',
    this.keyframes = const <Keyframe>[],
  });

  final String text;
  double x;
  double y;
  double fontSize;
  int color;
  int startMs;
  int endMs;

  /// 'Roboto' | 'DejaVuSans' | 'NotoSansDevanagari' — bundled fonts,
  /// see the font assets in pubspec.yaml.
  String fontFamily;

  /// 'none' | 'fade' | 'slideUp' | 'slideLeft' | 'pop' | 'typewriter'.
  /// 'typewriter' is rendered as an opacity fade-in at export (the
  /// hardware text renderer cannot reveal text character by character).
  String animation;

  /// Animation keyframes; times are offsets from [startMs]. See [Keyframe].
  List<Keyframe> keyframes;

  Map<String, dynamic> toJson() => {
        'text': text,
        'x': x,
        'y': y,
        'fontSize': fontSize,
        'color': color,
        'startMs': startMs,
        'endMs': endMs,
        'fontFamily': fontFamily,
        'animation': animation,
        'keyframes': keyframes.map((k) => k.toJson()).toList(),
      };

  factory TextOverlay.fromJson(Map<String, dynamic> json) => TextOverlay(
        text: json['text'] as String,
        x: (json['x'] as num?)?.toDouble() ?? 0.5,
        y: (json['y'] as num?)?.toDouble() ?? 0.12,
        fontSize: (json['fontSize'] as num?)?.toDouble() ?? 48,
        color: json['color'] as int? ?? 0xFFFFFFFF,
        startMs: json['startMs'] as int? ?? 0,
        endMs: json['endMs'] as int? ?? 0,
        fontFamily: json['fontFamily'] as String? ?? 'Roboto',
        animation: json['animation'] as String? ?? 'none',
        keyframes: (json['keyframes'] as List<dynamic>? ?? [])
            .map((e) => Keyframe.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

/// An emoji sticker placed on the video. Rendered to a PNG at export time
/// (see StickerRenderer) and composited by the hardware engine.
/// [x] / [y] are the CENTRE of the sticker as fractions of the frame.
class StickerItem {
  StickerItem({
    required this.emoji,
    this.x = 0.5,
    this.y = 0.5,
    this.size = 120,
    this.startMs = 0,
    this.endMs = 0,
    this.keyframes = const <Keyframe>[],
  });

  final String emoji;
  double x;
  double y;
  double size;
  int startMs;
  int endMs;

  /// Animation keyframes; times are offsets from [startMs]. See [Keyframe].
  List<Keyframe> keyframes;

  Map<String, dynamic> toJson() => {
        'emoji': emoji,
        'x': x,
        'y': y,
        'size': size,
        'startMs': startMs,
        'endMs': endMs,
        'keyframes': keyframes.map((k) => k.toJson()).toList(),
      };

  factory StickerItem.fromJson(Map<String, dynamic> json) => StickerItem(
        emoji: json['emoji'] as String,
        x: (json['x'] as num?)?.toDouble() ?? 0.5,
        y: (json['y'] as num?)?.toDouble() ?? 0.5,
        size: (json['size'] as num?)?.toDouble() ?? 120,
        startMs: json['startMs'] as int? ?? 0,
        endMs: json['endMs'] as int? ?? 0,
        keyframes: (json['keyframes'] as List<dynamic>? ?? [])
            .map((e) => Keyframe.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

/// A second video or image placed over the main video (CapCut-style
/// overlay / PIP). [x] / [y] are the CENTRE of the overlay as fractions
/// of the frame — the same anchor text/stickers and the export use
/// (`x='W*<x>-w/2'`). [widthFrac] is the overlay width as a fraction of
/// the canvas width; the overlay keeps its own aspect ratio.
/// [startMs] / [endMs] are on the global timeline. [volume] only
/// applies to video overlays with an audio stream.
class OverlayItem {
  OverlayItem({
    required this.kind,
    required this.path,
    this.x = 0.5,
    this.y = 0.5,
    this.widthFrac = 0.4,
    this.startMs = 0,
    this.endMs = 0,
    this.volume = 0.8,
  });

  /// 'video' | 'image'.
  final String kind;
  final String path;
  double x;
  double y;
  double widthFrac;
  int startMs;
  int endMs;
  double volume;

  bool get isVideo => kind == 'video';

  Map<String, dynamic> toJson() => {
        'kind': kind,
        'path': path,
        'x': x,
        'y': y,
        'widthFrac': widthFrac,
        'startMs': startMs,
        'endMs': endMs,
        'volume': volume,
      };

  factory OverlayItem.fromJson(Map<String, dynamic> json) => OverlayItem(
        kind: json['kind'] as String? ?? 'image',
        path: json['path'] as String? ?? '',
        x: (json['x'] as num?)?.toDouble() ?? 0.5,
        y: (json['y'] as num?)?.toDouble() ?? 0.5,
        widthFrac: (json['widthFrac'] as num?)?.toDouble() ?? 0.4,
        startMs: json['startMs'] as int? ?? 0,
        endMs: json['endMs'] as int? ?? 0,
        volume: (json['volume'] as num?)?.toDouble() ?? 0.8,
      );
}

/// A colour filter preset. [previewMatrix] is the look as a 4x5
/// row-major colour matrix (20 floats, values in 0..255 colour space):
/// the app preview applies it with a ColorFiltered widget, and export
/// applies the same matrix (scaled by intensity and composed with the
/// global adjustments — see [combinedMatrix]) in the hardware engine.
class FilterPreset {
  const FilterPreset({
    required this.id,
    required this.name,
    required this.previewMatrix,
  });

  final String id;
  final String name;
  final List<double> previewMatrix;

  static const List<double> _identity = <double>[
    1, 0, 0, 0, 0, //
    0, 1, 0, 0, 0, //
    0, 0, 1, 0, 0, //
    0, 0, 0, 1, 0,
  ];

  static const List<FilterPreset> all = <FilterPreset>[
    FilterPreset(
      id: 'none',
      name: 'None',
      previewMatrix: _identity,
    ),
    FilterPreset(
      id: 'bright',
      name: 'Bright',
      previewMatrix: <double>[
        1.1, 0, 0, 0, 28, //
        0, 1.1, 0, 0, 28, //
        0, 0, 1.1, 0, 28, //
        0, 0, 0, 1, 0,
      ],
    ),
    FilterPreset(
      id: 'warm',
      name: 'Warm',
      // Lower Kelvin = warmer. (Was 6500 before, which is neutral and
      // made "Warm" do almost nothing while "Cool" warmed the video.)
      previewMatrix: <double>[
        1.15, 0, 0, 0, 12, //
        0, 1.02, 0, 0, 0, //
        0, 0, 0.85, 0, 0, //
        0, 0, 0, 1, 0,
      ],
    ),
    FilterPreset(
      id: 'cool',
      name: 'Cool',
      // Higher Kelvin = cooler.
      previewMatrix: <double>[
        0.9, 0, 0, 0, 0, //
        0, 1.0, 0, 0, 0, //
        0, 0, 1.18, 0, 10, //
        0, 0, 0, 1, 0,
      ],
    ),
    FilterPreset(
      id: 'vivid',
      name: 'Vivid',
      previewMatrix: <double>[
        1.25, 0, 0, 0, -10, //
        0, 1.25, 0, 0, -10, //
        0, 0, 1.25, 0, -10, //
        0, 0, 0, 1, 0,
      ],
    ),
    FilterPreset(
      id: 'mono',
      name: 'Mono',
      previewMatrix: <double>[
        0.33, 0.33, 0.33, 0, 0, //
        0.33, 0.33, 0.33, 0, 0, //
        0.33, 0.33, 0.33, 0, 0, //
        0, 0, 0, 1, 0,
      ],
    ),
    FilterPreset(
      id: 'sepia',
      name: 'Sepia',
      previewMatrix: <double>[
        0.393, 0.769, 0.189, 0, 0, //
        0.349, 0.686, 0.168, 0, 0, //
        0.272, 0.534, 0.131, 0, 0, //
        0, 0, 0, 1, 0,
      ],
    ),
    FilterPreset(
      id: 'faded',
      name: 'Faded',
      previewMatrix: <double>[
        0.9, 0, 0, 0, 35, //
        0, 0.9, 0, 0, 35, //
        0, 0, 0.9, 0, 35, //
        0, 0, 0, 1, 0,
      ],
    ),
  ];

  static FilterPreset byId(String id) =>
      all.firstWhere((f) => f.id == id, orElse: () => all.first);

  /// The colour matrix the hardware engine applies for one clip: the
  /// clip's [preset] scaled by [intensity], with the global
  /// [brightness] / [contrast] / [saturation] adjustments composed on
  /// top. This mirrors what the old FFmpeg export did: eq-based presets
  /// scale smoothly, while non-eq presets (mono, sepia) apply in full
  /// when intensity >= 0.5 and are skipped below that; the global
  /// adjustments are one brightness/contrast pass followed by a
  /// saturation mix, like FFmpeg's `eq` filter.
  ///
  /// Returns the 4x4 matrix as 16 doubles (row-major) plus the RGBA
  /// offsets as 4 doubles, both in 0..255 colour space (the alpha
  /// offset is always 0). The engine applies
  /// `out = matrix * in + offset` per pixel.
  static ({List<double> matrix16, List<double> offset4}) combinedMatrix({
    required FilterPreset preset,
    required double intensity,
    required double brightness,
    required double contrast,
    required double saturation,
  }) {
    // Split the preset's 4x5 preview matrix into a 4x4 + offset.
    final p4 = List<double>.filled(16, 0);
    final pOff = List<double>.filled(4, 0);
    for (var r = 0; r < 4; r++) {
      for (var c = 0; c < 4; c++) {
        p4[r * 4 + c] = preset.previewMatrix[r * 5 + c];
      }
      pOff[r] = preset.previewMatrix[r * 5 + 4];
    }

    // Scale the preset by intensity.
    const id4 = <double>[
      1, 0, 0, 0, //
      0, 1, 0, 0, //
      0, 0, 1, 0, //
      0, 0, 0, 1,
    ];
    final t = intensity.clamp(0.0, 1.0).toDouble();
    if (preset.id == 'mono' || preset.id == 'sepia') {
      if (t < 0.5) {
        p4.setAll(0, id4);
        pOff.fillRange(0, 4, 0);
      }
    } else {
      for (var i = 0; i < 16; i++) {
        p4[i] = id4[i] + (p4[i] - id4[i]) * t;
      }
      for (var r = 0; r < 4; r++) {
        pOff[r] *= t;
      }
    }

    // Global adjustments, as one 4x4 + offset in 0..255 space:
    // brightness/contrast first (out = c*in + 127.5*(1-c) + b*255),
    // then saturation mixed around luma
    // (luma = 0.299R + 0.587G + 0.114B), like FFmpeg's eq filter.
    final c = contrast;
    final b = brightness.clamp(-1.0, 1.0).toDouble();
    final s = saturation;
    final bcOff = 127.5 * (1 - c) + b * 255;
    final bc4 = <double>[
      c, 0, 0, 0, //
      0, c, 0, 0, //
      0, 0, c, 0, //
      0, 0, 0, 1,
    ];
    final bcOffVec = <double>[bcOff, bcOff, bcOff, 0];
    // Saturation: out = luma + s*(in - luma), i.e. each row is
    // [0.299 + 0.701s, 0.587(1-s), 0.114(1-s)] (and permutations);
    // alpha passes through.
    final sat4 = <double>[
      0.299 + 0.701 * s, 0.587 * (1 - s), 0.114 * (1 - s), 0, //
      0.299 * (1 - s), 0.587 + 0.413 * s, 0.114 * (1 - s), 0, //
      0.299 * (1 - s), 0.587 * (1 - s), 0.114 + 0.886 * s, 0, //
      0, 0, 0, 1,
    ];
    // adjustments = saturation * brightness/contrast.
    final adj4 = _mul44(sat4, bc4);
    final adjOff = _mul44x4(sat4, bcOffVec);
    // final = adjustments * preset.
    final matrix16 = _mul44(adj4, p4);
    final presetOff = _mul44x4(adj4, pOff);
    final offset4 = <double>[
      presetOff[0] + adjOff[0],
      presetOff[1] + adjOff[1],
      presetOff[2] + adjOff[2],
      presetOff[3] + adjOff[3],
    ];
    return (matrix16: matrix16, offset4: offset4);
  }

  static List<double> _mul44(List<double> a, List<double> b) {
    final out = List<double>.filled(16, 0);
    for (var r = 0; r < 4; r++) {
      for (var c = 0; c < 4; c++) {
        var sum = 0.0;
        for (var k = 0; k < 4; k++) {
          sum += a[r * 4 + k] * b[k * 4 + c];
        }
        out[r * 4 + c] = sum;
      }
    }
    return out;
  }

  static List<double> _mul44x4(List<double> m, List<double> v) {
    final out = List<double>.filled(4, 0);
    for (var r = 0; r < 4; r++) {
      var sum = 0.0;
      for (var k = 0; k < 4; k++) {
        sum += m[r * 4 + k] * v[k];
      }
      out[r] = sum;
    }
    return out;
  }
}

/// How clips join together on export. The hardware engine crossfades
/// clips with the named transition: none — plain concat; fade — `fade`;
/// wipeLeft — `wipeleft`; slideLeft — `slideleft`; dissolve —
/// `dissolve`; circleOpen — `circleopen`.
enum TransitionType { none, fade, wipeLeft, slideLeft, dissolve, circleOpen }

/// A whole editing project. Saved as JSON in the app documents directory
/// (see ProjectStore) so projects survive app restarts.
class ProjectData {
  ProjectData({
    required this.id,
    required this.name,
    required this.createdAt,
    this.clips = const <VideoClip>[],
    this.texts = const <TextOverlay>[],
    this.stickers = const <StickerItem>[],
    this.overlays = const <OverlayItem>[],
    this.musicPath,
    this.musicName,
    this.musicVolume = 0.7,
    this.transition = TransitionType.none,
    this.exportHeight = 1080,
    this.canvas = 'source',
    this.rotation = 0,
    this.flipH = false,
    this.flipV = false,
    this.filterIntensity = 1.0,
    this.brightness = 0.0,
    this.contrast = 1.0,
    this.saturation = 1.0,
    this.exportFps = 30,
    this.exportBitrateKbps = 0,
    this.voiceoverPath,
    this.voiceoverVolume = 1.0,
    this.chromaColor = 0xFF00FF00,
    this.chromaSimilarity = 0.3,
    this.chromaBlend = 0.1,
    this.musicTrimStartMs = 0,
    this.musicOffsetMs = 0,
    this.audioTracks = const <AudioTrack>[],
  });

  final String id;
  String name;
  final DateTime createdAt;
  List<VideoClip> clips;
  List<TextOverlay> texts;
  List<StickerItem> stickers;
  List<OverlayItem> overlays;
  String? musicPath;
  String? musicName;
  double musicVolume;
  TransitionType transition;
  int exportHeight;

  /// Export canvas: 'source' | '9:16' | '16:9' | '1:1' | '4:3'.
  /// 'source' keeps the first clip's aspect (see [exportWidth]).
  String canvas;

  /// Clockwise rotation in degrees: 0 | 90 | 180 | 270.
  int rotation;

  /// Mirror horizontally / vertically.
  bool flipH;
  bool flipV;

  /// Strength of the per-clip filter presets, 0.0 - 1.0 (1.0 == full).
  /// Matrix-based presets scale smoothly; non-eq presets (mono, sepia)
  /// apply in full when intensity >= 0.5 and are skipped below that
  /// (see [FilterPreset.combinedMatrix]).
  double filterIntensity;

  /// Global adjustments applied on top of the presets: brightness
  /// -1.0 - 1.0 (0 == unchanged), contrast and saturation multipliers
  /// (1.0 == unchanged).
  double brightness;
  double contrast;
  double saturation;

  /// Export frame rate (e.g. 24 / 30 / 60).
  int exportFps;

  /// Export video bitrate in kbps. 0 == constant-quality mode (CRF 23).
  int exportBitrateKbps;

  /// Recorded voiceover file, mixed under the video like the music track.
  String? voiceoverPath;
  double voiceoverVolume;

  /// Chroma-key settings for clips with [VideoClip.chromaKey] set.
  /// [chromaColor] is an ARGB colour (green by default).
  int chromaColor;
  double chromaSimilarity;
  double chromaBlend;

  /// Music trim / placement: skip this far into the music file, and
  /// delay the music by this much on the timeline.
  int musicTrimStartMs;
  int musicOffsetMs;

  /// Extra audio tracks mixed in at their [AudioTrack.startMs].
  List<AudioTrack> audioTracks;

  /// Total timeline length after trims and speed changes. With a
  /// transition other than [TransitionType.none] the crossfade overlaps
  /// shorten the output; use [HardwareExporter] for the exact export length.
  double get totalMs =>
      clips.fold(0.0, (sum, c) => sum + c.outputMs);

  /// Export frame width for [exportHeight] and [canvas]. 'source' uses
  /// the first clip's aspect; the model stores no clip dimensions, so
  /// 'source' falls back to 16:9 here (the exporter still pads every
  /// clip to this canvas, so mixed-orientation projects export cleanly).
  /// Always even, as H.264 requires.
  int get exportWidth {
    final h = exportHeight;
    double w;
    switch (canvas) {
      case '16:9':
        w = h * 16 / 9;
      case '9:16':
        w = h * 9 / 16;
      case '1:1':
        w = h.toDouble();
      case '4:3':
        w = h * 4 / 3;
      case 'source':
      default:
        w = h * 16 / 9;
    }
    final even = (w / 2).round() * 2;
    return even < 2 ? 2 : even;
  }

  /// True when any clip's source file no longer exists on disk. Such a
  /// project is still listed (see ProjectStore.loadAll) so the user can
  /// relink or delete it instead of it silently vanishing.
  bool get hasMissingMedia =>
      clips.any((c) => !File(c.path).existsSync());

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'createdAt': createdAt.toIso8601String(),
        'clips': clips.map((c) => c.toJson()).toList(),
        'texts': texts.map((t) => t.toJson()).toList(),
        'stickers': stickers.map((s) => s.toJson()).toList(),
        'overlays': overlays.map((o) => o.toJson()).toList(),
        'musicPath': musicPath,
        'musicName': musicName,
        'musicVolume': musicVolume,
        'transition': transition.name,
        'exportHeight': exportHeight,
        'canvas': canvas,
        'rotation': rotation,
        'flipH': flipH,
        'flipV': flipV,
        'filterIntensity': filterIntensity,
        'brightness': brightness,
        'contrast': contrast,
        'saturation': saturation,
        'exportFps': exportFps,
        'exportBitrateKbps': exportBitrateKbps,
        'voiceoverPath': voiceoverPath,
        'voiceoverVolume': voiceoverVolume,
        'chromaColor': chromaColor,
        'chromaSimilarity': chromaSimilarity,
        'chromaBlend': chromaBlend,
        'musicTrimStartMs': musicTrimStartMs,
        'musicOffsetMs': musicOffsetMs,
        'audioTracks': audioTracks.map((a) => a.toJson()).toList(),
      };

  factory ProjectData.fromJson(Map<String, dynamic> json) => ProjectData(
        id: json['id'] as String,
        name: json['name'] as String? ?? 'Untitled Project',
        createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ??
            DateTime.now(),
        clips: (json['clips'] as List<dynamic>? ?? [])
            .map((e) => VideoClip.fromJson(e as Map<String, dynamic>))
            .toList(),
        texts: (json['texts'] as List<dynamic>? ?? [])
            .map((e) => TextOverlay.fromJson(e as Map<String, dynamic>))
            .toList(),
        stickers: (json['stickers'] as List<dynamic>? ?? [])
            .map((e) => StickerItem.fromJson(e as Map<String, dynamic>))
            .toList(),
        overlays: (json['overlays'] as List<dynamic>? ?? [])
            .map((e) => OverlayItem.fromJson(e as Map<String, dynamic>))
            .toList(),
        musicPath: json['musicPath'] as String?,
        musicName: json['musicName'] as String?,
        musicVolume: (json['musicVolume'] as num?)?.toDouble() ?? 0.7,
        transition: TransitionType.values.firstWhere(
          (t) => t.name == (json['transition'] as String? ?? 'none'),
          orElse: () => TransitionType.none,
        ),
        exportHeight: json['exportHeight'] as int? ?? 1080,
        canvas: json['canvas'] as String? ?? 'source',
        rotation: json['rotation'] as int? ?? 0,
        flipH: json['flipH'] as bool? ?? false,
        flipV: json['flipV'] as bool? ?? false,
        filterIntensity: (json['filterIntensity'] as num?)?.toDouble() ?? 1.0,
        brightness: (json['brightness'] as num?)?.toDouble() ?? 0.0,
        contrast: (json['contrast'] as num?)?.toDouble() ?? 1.0,
        saturation: (json['saturation'] as num?)?.toDouble() ?? 1.0,
        exportFps: json['exportFps'] as int? ?? 30,
        exportBitrateKbps: json['exportBitrateKbps'] as int? ?? 0,
        voiceoverPath: json['voiceoverPath'] as String?,
        voiceoverVolume: (json['voiceoverVolume'] as num?)?.toDouble() ?? 1.0,
        chromaColor: json['chromaColor'] as int? ?? 0xFF00FF00,
        chromaSimilarity:
            (json['chromaSimilarity'] as num?)?.toDouble() ?? 0.3,
        chromaBlend: (json['chromaBlend'] as num?)?.toDouble() ?? 0.1,
        musicTrimStartMs: json['musicTrimStartMs'] as int? ?? 0,
        musicOffsetMs: json['musicOffsetMs'] as int? ?? 0,
        audioTracks: (json['audioTracks'] as List<dynamic>? ?? [])
            .map((e) => AudioTrack.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  String toJsonString() => jsonEncode(toJson());

  factory ProjectData.fromJsonString(String source) =>
      ProjectData.fromJson(jsonDecode(source) as Map<String, dynamic>);
}
