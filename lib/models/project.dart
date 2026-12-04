import 'dart:convert';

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
  }) : trimEndMs = trimEndMs ?? durationMs;

  final String path;
  final int durationMs;
  int trimStartMs;
  int trimEndMs;
  double speed;
  String filterId;
  String? thumbnailPath;

  /// Length of the clip after trimming and speed change.
  double get outputMs => (trimEndMs - trimStartMs) / speed;

  Map<String, dynamic> toJson() => {
        'path': path,
        'durationMs': durationMs,
        'trimStartMs': trimStartMs,
        'trimEndMs': trimEndMs,
        'speed': speed,
        'filterId': filterId,
        'thumbnailPath': thumbnailPath,
      };

  factory VideoClip.fromJson(Map<String, dynamic> json) => VideoClip(
        path: json['path'] as String,
        durationMs: json['durationMs'] as int,
        trimStartMs: json['trimStartMs'] as int? ?? 0,
        trimEndMs: json['trimEndMs'] as int?,
        speed: (json['speed'] as num?)?.toDouble() ?? 1.0,
        filterId: json['filterId'] as String? ?? 'none',
        thumbnailPath: json['thumbnailPath'] as String?,
      );
}

/// Text drawn on top of the video. [x] / [y] are relative positions
/// (0.0 - 1.0) across the video frame. Times are on the global timeline.
class TextOverlay {
  TextOverlay({
    required this.text,
    this.x = 0.5,
    this.y = 0.12,
    this.fontSize = 48,
    this.color = 0xFFFFFFFF,
    this.startMs = 0,
    this.endMs = 0,
  });

  final String text;
  double x;
  double y;
  double fontSize;
  int color;
  int startMs;
  int endMs;

  Map<String, dynamic> toJson() => {
        'text': text,
        'x': x,
        'y': y,
        'fontSize': fontSize,
        'color': color,
        'startMs': startMs,
        'endMs': endMs,
      };

  factory TextOverlay.fromJson(Map<String, dynamic> json) => TextOverlay(
        text: json['text'] as String,
        x: (json['x'] as num?)?.toDouble() ?? 0.5,
        y: (json['y'] as num?)?.toDouble() ?? 0.12,
        fontSize: (json['fontSize'] as num?)?.toDouble() ?? 48,
        color: json['color'] as int? ?? 0xFFFFFFFF,
        startMs: json['startMs'] as int? ?? 0,
        endMs: json['endMs'] as int? ?? 0,
      );
}

/// An emoji sticker placed on the video. Rendered to a PNG at export time
/// (see StickerRenderer) and composited with FFmpeg's overlay filter.
class StickerItem {
  StickerItem({
    required this.emoji,
    this.x = 0.5,
    this.y = 0.5,
    this.size = 120,
    this.startMs = 0,
    this.endMs = 0,
  });

  final String emoji;
  double x;
  double y;
  double size;
  int startMs;
  int endMs;

  Map<String, dynamic> toJson() => {
        'emoji': emoji,
        'x': x,
        'y': y,
        'size': size,
        'startMs': startMs,
        'endMs': endMs,
      };

  factory StickerItem.fromJson(Map<String, dynamic> json) => StickerItem(
        emoji: json['emoji'] as String,
        x: (json['x'] as num?)?.toDouble() ?? 0.5,
        y: (json['y'] as num?)?.toDouble() ?? 0.5,
        size: (json['size'] as num?)?.toDouble() ?? 120,
        startMs: json['startMs'] as int? ?? 0,
        endMs: json['endMs'] as int? ?? 0,
      );
}

/// A colour filter preset. [ffmpegFilter] is the FFmpeg video filter applied
/// at export. [previewMatrix] approximates the same look in the app preview
/// with a ColorFiltered widget (the real filter is only applied on export).
class FilterPreset {
  const FilterPreset({
    required this.id,
    required this.name,
    required this.ffmpegFilter,
    required this.previewMatrix,
  });

  final String id;
  final String name;
  final String ffmpegFilter;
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
      ffmpegFilter: '',
      previewMatrix: _identity,
    ),
    FilterPreset(
      id: 'bright',
      name: 'Bright',
      ffmpegFilter: 'eq=brightness=0.12:contrast=1.05:saturation=1.1',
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
      ffmpegFilter: 'eq=brightness=0.02:saturation=1.25,colortemperature=temperature=6500',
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
      ffmpegFilter: 'eq=brightness=0.02:saturation=1.15,colortemperature=temperature=4500',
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
      ffmpegFilter: 'eq=contrast=1.15:saturation=1.6',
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
      ffmpegFilter: 'hue=s=0',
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
      ffmpegFilter: 'colorchannelmixer=.393:.769:.189:0:.349:.686:.168:0:.272:.534:.131',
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
      ffmpegFilter: 'eq=brightness=0.08:contrast=0.85:saturation=0.8',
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
}

/// How clips join together on export.
enum TransitionType { none, fade }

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
    this.musicPath,
    this.musicName,
    this.musicVolume = 0.7,
    this.transition = TransitionType.none,
    this.exportHeight = 1080,
  });

  final String id;
  String name;
  final DateTime createdAt;
  List<VideoClip> clips;
  List<TextOverlay> texts;
  List<StickerItem> stickers;
  String? musicPath;
  String? musicName;
  double musicVolume;
  TransitionType transition;
  int exportHeight;

  /// Total timeline length after trims and speed changes.
  double get totalMs =>
      clips.fold(0.0, (sum, c) => sum + c.outputMs);

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'createdAt': createdAt.toIso8601String(),
        'clips': clips.map((c) => c.toJson()).toList(),
        'texts': texts.map((t) => t.toJson()).toList(),
        'stickers': stickers.map((s) => s.toJson()).toList(),
        'musicPath': musicPath,
        'musicName': musicName,
        'musicVolume': musicVolume,
        'transition': transition.name,
        'exportHeight': exportHeight,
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
        musicPath: json['musicPath'] as String?,
        musicName: json['musicName'] as String?,
        musicVolume: (json['musicVolume'] as num?)?.toDouble() ?? 0.7,
        transition: TransitionType.values.firstWhere(
          (t) => t.name == (json['transition'] as String? ?? 'none'),
          orElse: () => TransitionType.none,
        ),
        exportHeight: json['exportHeight'] as int? ?? 1080,
      );

  String toJsonString() => jsonEncode(toJson());

  factory ProjectData.fromJsonString(String source) =>
      ProjectData.fromJson(jsonDecode(source) as Map<String, dynamic>);
}
