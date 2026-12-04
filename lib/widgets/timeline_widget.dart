import 'dart:io';

import 'package:flutter/material.dart';

import '../models/project.dart';
import '../theme.dart';

/// The VN-style timeline: a horizontal row of clip cards with filmstrip
/// thumbnails, a per-clip waveform strip, and a playhead line.
///
/// - Tap a clip to select it; long-press and drag a clip onto another to
///   reorder.
/// - Drag the left/right edge handles of a clip card to trim it.
/// - Drag the scrub strip (or the waveform) to move the playhead; tapping
///   the waveform seeks to that clip's offset, not to a fraction of the
///   whole timeline. Clips without audio show a flat line.
class TimelineWidget extends StatefulWidget {
  const TimelineWidget({
    super.key,
    required this.project,
    required this.selectedClip,
    required this.onSelectClip,
    required this.onAddClip,
    required this.onSeek,
    required this.playheadMs,
    required this.waveformPaths,
    this.filmstrips = const <int, List<String>>{},
    this.onTrimClip,
    this.onTrimEnd,
    this.onReorderClip,
    this.zoom = 1.0,
    @Deprecated('Use waveformPaths') this.waveformPath,
  });

  final ProjectData project;
  final int selectedClip;
  final ValueChanged<int> onSelectClip;
  final VoidCallback onAddClip;
  final ValueChanged<double> onSeek;
  final double playheadMs;

  /// Waveform image path per clip index; null entry = silent/unrenderable
  /// clip (flat line). Kept as a map so clips line up with their own audio.
  final Map<int, String?> waveformPaths;

  /// Filmstrip thumbnails per clip index (several frames per clip).
  final Map<int, List<String>> filmstrips;

  /// Called live while a trim handle is dragged (new trim start/end in
  /// source ms). The editor updates the clip and rebuilds.
  final void Function(int index, int trimStartMs, int trimEndMs)? onTrimClip;

  /// Called when a trim drag ends (editor saves).
  final VoidCallback? onTrimEnd;

  /// Move clip [oldIndex] to [newIndex].
  final void Function(int oldIndex, int newIndex)? onReorderClip;

  final double zoom;

  /// Legacy single-waveform path (unused; kept so old call sites still
  /// compile if they pass it). Prefer [waveformPaths].
  final String? waveformPath;

  @override
  State<TimelineWidget> createState() => _TimelineWidgetState();
}

class _TimelineWidgetState extends State<TimelineWidget> {
  double _clipWidth(VideoClip clip) =>
      (clip.outputMs / 1000 * 26 * widget.zoom).clamp(72.0, 320.0);

  double _clipStartMs(int index) {
    var start = 0.0;
    for (var i = 0; i < index; i++) {
      start += widget.project.clips[i].outputMs;
    }
    return start;
  }

  double _totalWidth() {
    var w = 0.0;
    for (final clip in widget.project.clips) {
      w += _clipWidth(clip) + 8;
    }
    return w + 80; // add-clip card
  }

  double _playheadX() {
    var x = 0.0;
    var remaining = widget.playheadMs;
    for (var i = 0; i < widget.project.clips.length; i++) {
      final clip = widget.project.clips[i];
      final w = _clipWidth(clip) + 8;
      if (remaining <= clip.outputMs) {
        return x + (remaining / clip.outputMs) * (w - 8);
      }
      remaining -= clip.outputMs;
      x += w;
    }
    return x;
  }

  /// Global timeline ms at horizontal offset [x] inside the scroll content.
  double _msAtX(double x) {
    var acc = 0.0;
    var ms = 0.0;
    for (var i = 0; i < widget.project.clips.length; i++) {
      final clip = widget.project.clips[i];
      final w = _clipWidth(clip) + 8;
      if (x <= acc + w) {
        final frac = ((x - acc) / (w - 8)).clamp(0.0, 1.0);
        return ms + frac * clip.outputMs;
      }
      acc += w;
      ms += clip.outputMs;
    }
    return widget.project.totalMs;
  }

  String _fmt(double ms) {
    final total = (ms / 1000).round();
    final m = total ~/ 60;
    final s = total % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.project.totalMs;
    final contentWidth = _totalWidth();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: 166,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SizedBox(
              width: contentWidth,
              child: Stack(
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Scrub strip: drag anywhere here to move the playhead.
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapDown: (d) =>
                            widget.onSeek(_msAtX(d.localPosition.dx)),
                        onHorizontalDragUpdate: (d) => widget.onSeek(
                          _msAtX(d.localPosition.dx),
                        ),
                        child: Container(
                          height: 18,
                          color: Colors.transparent,
                          child: Row(
                            children: [
                              const Icon(Icons.unfold_more,
                                  size: 14,
                                  color: EdivisonTheme.textMuted),
                              const SizedBox(width: 4),
                              Text(
                                'Drag to scrub',
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: EdivisonTheme.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      // Clip row.
                      SizedBox(
                        height: 96,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (var i = 0;
                                i < widget.project.clips.length;
                                i++)
                              _ReorderableClip(
                                index: i,
                                clip: widget.project.clips[i],
                                width: _clipWidth(widget.project.clips[i]),
                                selected: i == widget.selectedClip,
                                filmstrip:
                                    widget.filmstrips[i] ?? const <String>[],
                                onTap: () => widget.onSelectClip(i),
                                onTrim: widget.onTrimClip == null
                                    ? null
                                    : (startMs, endMs) => widget.onTrimClip!(
                                        i, startMs, endMs),
                                onTrimEnd: widget.onTrimEnd,
                                onReorder: widget.onReorderClip,
                              ),
                            _AddClipCard(onTap: widget.onAddClip),
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      // Per-clip waveform strip.
                      SizedBox(
                        height: 44,
                        child: Row(
                          children: [
                            for (var i = 0;
                                i < widget.project.clips.length;
                                i++)
                              _WaveformSegment(
                                width: _clipWidth(widget.project.clips[i]),
                                path: widget.waveformPaths[i],
                                onSeekFraction: (frac) => widget.onSeek(
                                  _clipStartMs(i) +
                                      frac *
                                          widget.project.clips[i].outputMs,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (widget.project.clips.isNotEmpty)
                    Positioned(
                      left: _playheadX(),
                      top: 0,
                      bottom: 0,
                      child: Container(
                        width: 2,
                        color: EdivisonTheme.accent,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              const Icon(Icons.music_note,
                  size: 14, color: EdivisonTheme.textMuted),
              const SizedBox(width: 4),
              Text(
                widget.project.musicName == null
                    ? 'No music — tap Music to add a song'
                    : 'Music • ${widget.project.musicName}',
                style: const TextStyle(
                  color: EdivisonTheme.textMuted,
                  fontSize: 12,
                ),
              ),
              const Spacer(),
              Text(
                '${_fmt(widget.playheadMs)} / ${_fmt(total)}',
                style: const TextStyle(
                  color: EdivisonTheme.textMuted,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// One clip card wrapped in a drag target (reorder) + long-press draggable,
/// with left/right trim handles.
class _ReorderableClip extends StatelessWidget {
  const _ReorderableClip({
    required this.index,
    required this.clip,
    required this.width,
    required this.selected,
    required this.filmstrip,
    required this.onTap,
    this.onTrim,
    this.onTrimEnd,
    this.onReorder,
  });

  final int index;
  final VideoClip clip;
  final double width;
  final bool selected;
  final List<String> filmstrip;
  final VoidCallback onTap;
  final void Function(int trimStartMs, int trimEndMs)? onTrim;
  final VoidCallback? onTrimEnd;
  final void Function(int oldIndex, int newIndex)? onReorder;

  @override
  Widget build(BuildContext context) {
    final card = _ClipCard(
      clip: clip,
      index: index,
      width: width,
      selected: selected,
      filmstrip: filmstrip,
      onTap: onTap,
      onTrimStart: onTrim == null
          ? null
          : (dx) {
              final srcDelta = (dx / width * clip.outputMs * clip.speed)
                  .round();
              final next = (clip.trimStartMs + srcDelta)
                  .clamp(0, clip.trimEndMs - 300);
              onTrim!(next, clip.trimEndMs);
            },
      onTrimEndEdge: onTrim == null
          ? null
          : (dx) {
              final srcDelta = (dx / width * clip.outputMs * clip.speed)
                  .round();
              final next = (clip.trimEndMs + srcDelta)
                  .clamp(clip.trimStartMs + 300, clip.durationMs);
              onTrim!(clip.trimStartMs, next);
            },
      onTrimEnd: onTrimEnd,
    );
    if (onReorder == null) return card;
    return DragTarget<int>(
      onAcceptWithDetails: (details) {
        if (details.data != index) onReorder!(details.data, index);
      },
      builder: (context, candidate, rejected) {
        final hovering = candidate.isNotEmpty;
        return Container(
          decoration: hovering
              ? BoxDecoration(
                  border: Border.all(
                    color: EdivisonTheme.accent,
                    width: 2,
                  ),
                  borderRadius: BorderRadius.circular(10),
                )
              : null,
          child: LongPressDraggable<int>(
            data: index,
            feedback: Material(
              color: Colors.transparent,
              child: Opacity(opacity: 0.85, child: card),
            ),
            childWhenDragging: Opacity(opacity: 0.35, child: card),
            child: card,
          ),
        );
      },
    );
  }
}

class _ClipCard extends StatelessWidget {
  const _ClipCard({
    required this.clip,
    required this.index,
    required this.width,
    required this.selected,
    required this.filmstrip,
    required this.onTap,
    this.onTrimStart,
    this.onTrimEndEdge,
    this.onTrimEnd,
  });

  final VideoClip clip;
  final int index;
  final double width;
  final bool selected;
  final List<String> filmstrip;
  final VoidCallback onTap;
  final void Function(double dx)? onTrimStart;
  final void Function(double dx)? onTrimEndEdge;
  final VoidCallback? onTrimEnd;

  @override
  Widget build(BuildContext context) {
    final seconds = (clip.outputMs / 1000).toStringAsFixed(1);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: width,
        margin: const EdgeInsets.only(right: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                Container(
                  height: 64,
                  decoration: BoxDecoration(
                    color: EdivisonTheme.track,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: selected
                          ? EdivisonTheme.accent
                          : Colors.transparent,
                      width: 2,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _thumbnailStrip(),
                ),
                if (onTrimStart != null)
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: 16,
                    child: _TrimHandle(
                      onDrag: onTrimStart!,
                      onEnd: onTrimEnd,
                      isStart: true,
                    ),
                  ),
                if (onTrimEndEdge != null)
                  Positioned(
                    right: 0,
                    top: 0,
                    bottom: 0,
                    width: 16,
                    child: _TrimHandle(
                      onDrag: onTrimEndEdge!,
                      onEnd: onTrimEnd,
                      isStart: false,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Clip ${index + 1} • ${seconds}s',
              style: TextStyle(
                fontSize: 11,
                color: selected
                    ? EdivisonTheme.accentDark
                    : EdivisonTheme.textMuted,
                fontWeight:
                    selected ? FontWeight.w700 : FontWeight.normal,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _thumbnailStrip() {
    final frames = filmstrip
        .where((p) => File(p).existsSync())
        .toList();
    if (frames.isNotEmpty) {
      return Row(
        children: [
          for (final path in frames)
            Expanded(
              child: Image.file(
                File(path),
                fit: BoxFit.cover,
                height: 64,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
        ],
      );
    }
    if (clip.thumbnailPath != null) {
      return Image.file(
        File(clip.thumbnailPath!),
        fit: BoxFit.cover,
        width: double.infinity,
        errorBuilder: (_, _, _) => _placeholder(),
      );
    }
    return _placeholder();
  }

  Widget _placeholder() => const Center(
        child: Icon(
          Icons.movie,
          color: EdivisonTheme.textMuted,
          size: 24,
        ),
      );
}

/// A trim handle: horizontal drag moves one edge of the clip's trim.
/// [onDrag] gets the *cumulative* dx since drag start, so the editor can
/// compute the new in/out point from the clip's trim at drag start — to
/// keep that simple the editor applies deltas incrementally instead, and
/// this handle reports per-update dx.
class _TrimHandle extends StatelessWidget {
  const _TrimHandle({
    required this.onDrag,
    required this.isStart,
    this.onEnd,
  });

  final void Function(double dx) onDrag;
  final bool isStart;
  final VoidCallback? onEnd;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onHorizontalDragUpdate: (details) => onDrag(details.delta.dx),
      onHorizontalDragEnd: (_) => onEnd?.call(),
      child: Container(
        color: EdivisonTheme.accent.withValues(alpha: 0.35),
        child: Center(
          child: Container(
            width: 4,
            height: 28,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
      ),
    );
  }
}

class _AddClipCard extends StatelessWidget {
  const _AddClipCard({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 72,
        height: 64,
        decoration: BoxDecoration(
          color: EdivisonTheme.accentSoft,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: EdivisonTheme.accent,
            style: BorderStyle.solid,
            width: 1.5,
          ),
        ),
        child: const Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.add, color: EdivisonTheme.accent),
            Text(
              'Add',
              style: TextStyle(
                fontSize: 11,
                color: EdivisonTheme.accentDark,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One clip's waveform segment. Tap or drag seeks within that clip only.
/// A null [path] (silent clip / render failure) draws a flat line.
class _WaveformSegment extends StatelessWidget {
  const _WaveformSegment({
    required this.width,
    required this.path,
    required this.onSeekFraction,
  });

  final double width;
  final String? path;
  final ValueChanged<double> onSeekFraction;

  @override
  Widget build(BuildContext context) {
    final p = path;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (d) => onSeekFraction(
        (d.localPosition.dx / width).clamp(0.0, 1.0),
      ),
      onHorizontalDragUpdate: (d) => onSeekFraction(
        (d.localPosition.dx / width).clamp(0.0, 1.0),
      ),
      child: Container(
        width: width,
        height: 44,
        margin: const EdgeInsets.only(right: 8),
        decoration: BoxDecoration(
          color: EdivisonTheme.track,
          borderRadius: BorderRadius.circular(8),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (p != null && File(p).existsSync())
              Image.file(
                File(p),
                fit: BoxFit.fill,
                errorBuilder: (_, _, _) => const _FlatLine(),
              )
            else
              const _FlatLine(),
          ],
        ),
      ),
    );
  }
}

class _FlatLine extends StatelessWidget {
  const _FlatLine();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        height: 2,
        color: EdivisonTheme.textMuted.withValues(alpha: 0.5),
      ),
    );
  }
}
