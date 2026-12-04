import 'dart:io';
import 'dart:math' as math;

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
    this.onTrimStart,
    this.onTrimEnd,
    this.onReorderClip,
    this.selectedOverlay,
    this.onSelectOverlay,
    this.onOverlayChange,
    this.onOverlayStart,
    this.onOverlayEnd,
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

  /// Called once when a trim drag starts (editor pushes one undo entry).
  final VoidCallback? onTrimStart;

  /// Called when a trim drag ends (editor saves).
  final VoidCallback? onTrimEnd;

  /// Move clip [oldIndex] to [newIndex].
  final void Function(int oldIndex, int newIndex)? onReorderClip;

  /// Selected overlay index on the overlay lane (null = none).
  final int? selectedOverlay;

  /// Tap an overlay block to select it in the editor.
  final ValueChanged<int>? onSelectOverlay;

  /// Called live while an overlay block / edge is dragged (new global
  /// start/end ms). The editor updates the overlay and rebuilds.
  final void Function(int index, int startMs, int endMs)? onOverlayChange;

  /// Called once when an overlay drag starts (editor pushes one undo).
  final VoidCallback? onOverlayStart;

  /// Called when an overlay drag ends (editor saves).
  final VoidCallback? onOverlayEnd;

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

  /// Horizontal offset (dp) inside the scroll content at global [ms],
  /// on the same per-clip scale as the clip row (so overlay blocks
  /// line up with the clips above them).
  double _xAtMs(double ms) {
    var x = 0.0;
    var remaining = ms;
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
          // 166 dp fits scrub + clips + waveform; the overlay lane
          // needs 220 dp. The editor's preview reserve (see
          // editor_screen.dart) tracks this, so keep them in sync.
          height: widget.project.overlays.isEmpty ? 166 : 220,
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
                                onTrimStart: widget.onTrimStart,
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
                      // Overlay (PIP) lane: one block per overlay, on the
                      // same horizontal scale as the clips above.
                      if (widget.project.overlays.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            const Icon(Icons.layers_outlined,
                                size: 12,
                                color: EdivisonTheme.textMuted),
                            const SizedBox(width: 4),
                            const Text(
                              'Overlay',
                              style: TextStyle(
                                fontSize: 11,
                                color: EdivisonTheme.textMuted,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        SizedBox(
                          height: 32,
                          child: Stack(
                            children: [
                              Container(
                                height: 32,
                                decoration: BoxDecoration(
                                  color: EdivisonTheme.track
                                      .withValues(alpha: 0.5),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                              for (var i = 0;
                                  i < widget.project.overlays.length;
                                  i++)
                                _OverlayBlock(
                                  index: i,
                                  overlay: widget.project.overlays[i],
                                  left: _xAtMs(widget
                                      .project.overlays[i].startMs
                                      .toDouble()),
                                  width: math.max(
                                    24.0,
                                    _xAtMs((widget.project.overlays[i]
                                                        .endMs >
                                                    0
                                                ? widget.project.overlays[i]
                                                    .endMs
                                                : total.round())
                                            .toDouble()) -
                                        _xAtMs(widget.project.overlays[i]
                                            .startMs
                                            .toDouble()),
                                  ),
                                  selected:
                                      widget.selectedOverlay == i,
                                  totalMs: total,
                                  msAtX: _msAtX,
                                  onTap: widget.onSelectOverlay == null
                                      ? null
                                      : () => widget.onSelectOverlay!(i),
                                  onChange: widget.onOverlayChange,
                                  onDragStart: widget.onOverlayStart,
                                  onDragEnd: widget.onOverlayEnd,
                                ),
                            ],
                          ),
                        ),
                      ],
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
///
/// Trim drags use a FIXED scale captured at drag start: the clip's trim
/// and the source-ms-per-dp scale at that moment. The handle reports the
/// cumulative dx since drag start, so the new in/out point is always
/// computed from the drag-start values — never from the clip's live
/// (shrinking) outputMs, which made the old per-update delta mapping
/// feel sticky and nonlinear.
class _ReorderableClip extends StatefulWidget {
  const _ReorderableClip({
    required this.index,
    required this.clip,
    required this.width,
    required this.selected,
    required this.filmstrip,
    required this.onTap,
    this.onTrim,
    this.onTrimStart,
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
  final VoidCallback? onTrimStart;
  final VoidCallback? onTrimEnd;
  final void Function(int oldIndex, int newIndex)? onReorder;

  @override
  State<_ReorderableClip> createState() => _ReorderableClipState();
}

class _ReorderableClipState extends State<_ReorderableClip> {
  // Trim values + scale captured when a handle drag starts.
  int _dragTrimStartMs = 0;
  int _dragTrimEndMs = 0;
  double _dragMsPerDp = 0;

  void _handleTrimDragStart() {
    _dragTrimStartMs = widget.clip.trimStartMs;
    _dragTrimEndMs = widget.clip.trimEndMs;
    // Fixed scale: trimmed source ms per dp of card width at drag start.
    _dragMsPerDp = widget.clip.trimmedMs / widget.width;
    widget.onTrimStart?.call();
  }

  @override
  Widget build(BuildContext context) {
    final clip = widget.clip;
    final width = widget.width;
    final card = _ClipCard(
      clip: clip,
      index: widget.index,
      width: width,
      selected: widget.selected,
      filmstrip: widget.filmstrip,
      onTap: widget.onTap,
      onTrimDragStart: widget.onTrim == null ? null : _handleTrimDragStart,
      onTrimStart: widget.onTrim == null
          ? null
          : (dx) {
              final srcDelta = (dx * _dragMsPerDp).round();
              final next = (_dragTrimStartMs + srcDelta)
                  .clamp(0, _dragTrimEndMs - 300);
              widget.onTrim!(next, _dragTrimEndMs);
            },
      onTrimEndEdge: widget.onTrim == null
          ? null
          : (dx) {
              final srcDelta = (dx * _dragMsPerDp).round();
              final next = (_dragTrimEndMs + srcDelta)
                  .clamp(_dragTrimStartMs + 300, clip.durationMs);
              widget.onTrim!(_dragTrimStartMs, next);
            },
      onTrimEnd: widget.onTrimEnd,
    );
    if (widget.onReorder == null) return card;
    return DragTarget<int>(
      onAcceptWithDetails: (details) {
        if (details.data != widget.index) {
          widget.onReorder!(details.data, widget.index);
        }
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
            data: widget.index,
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
    this.onTrimDragStart,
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
  final VoidCallback? onTrimDragStart;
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
                    width: 28,
                    child: _TrimHandle(
                      onDrag: onTrimStart!,
                      onStart: onTrimDragStart,
                      onEnd: onTrimEnd,
                      isStart: true,
                    ),
                  ),
                if (onTrimEndEdge != null)
                  Positioned(
                    right: 0,
                    top: 0,
                    bottom: 0,
                    width: 28,
                    child: _TrimHandle(
                      onDrag: onTrimEndEdge!,
                      onStart: onTrimDragStart,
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
/// [onDrag] gets the CUMULATIVE dx since drag start (not per-update
/// deltas), so the caller can compute the new in/out point from the
/// trim captured at drag start with a fixed scale. The touch target is
/// 28 dp wide while the visible bar stays slim (4 dp). The handle's own
/// horizontal-drag recogniser wins the gesture arena over the card's
/// LongPressDraggable as soon as the finger moves, so a trim drag never
/// turns into a reorder drag.
class _TrimHandle extends StatefulWidget {
  const _TrimHandle({
    required this.onDrag,
    required this.isStart,
    this.onStart,
    this.onEnd,
  });

  final void Function(double dx) onDrag;
  final bool isStart;
  final VoidCallback? onStart;
  final VoidCallback? onEnd;

  @override
  State<_TrimHandle> createState() => _TrimHandleState();
}

class _TrimHandleState extends State<_TrimHandle> {
  double _dx = 0;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onHorizontalDragStart: (_) {
        _dx = 0;
        widget.onStart?.call();
      },
      onHorizontalDragUpdate: (details) {
        _dx += details.delta.dx;
        widget.onDrag(_dx);
      },
      onHorizontalDragEnd: (_) => widget.onEnd?.call(),
      onHorizontalDragCancel: () => widget.onEnd?.call(),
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

/// One overlay block on the overlay lane. Drag the body to move it in
/// time; drag the left/right edge handles to change its in/out points.
/// All drags report cumulative dx from the values captured at drag
/// start (same pattern as the clip trim handles), converted back to
/// global ms with [msAtX] so the block stays on the clip scale.
class _OverlayBlock extends StatefulWidget {
  const _OverlayBlock({
    required this.index,
    required this.overlay,
    required this.left,
    required this.width,
    required this.selected,
    required this.totalMs,
    required this.msAtX,
    this.onTap,
    this.onChange,
    this.onDragStart,
    this.onDragEnd,
  });

  final int index;
  final OverlayItem overlay;
  final double left;
  final double width;
  final bool selected;
  final double totalMs;
  final double Function(double x) msAtX;
  final VoidCallback? onTap;
  final void Function(int index, int startMs, int endMs)? onChange;
  final VoidCallback? onDragStart;
  final VoidCallback? onDragEnd;

  @override
  State<_OverlayBlock> createState() => _OverlayBlockState();
}

class _OverlayBlockState extends State<_OverlayBlock> {
  double _dx = 0;
  int _dragStartMs = 0;
  int _dragEndMs = 0;

  void _beginDrag() {
    _dx = 0;
    _dragStartMs = widget.overlay.startMs;
    _dragEndMs = widget.overlay.endMs > 0
        ? widget.overlay.endMs
        : widget.totalMs.round();
    widget.onDragStart?.call();
  }

  void _moveBody(double dx) {
    final duration = _dragEndMs - _dragStartMs;
    final nextStart = widget
        .msAtX(widget.left + dx)
        .round()
        .clamp(0, math.max(0, widget.totalMs.round() - duration)).toInt();
    widget.onChange?.call(widget.index, nextStart, nextStart + duration);
  }

  void _moveStartEdge(double dx) {
    final nextStart = widget
        .msAtX(widget.left + dx)
        .round()
        .clamp(0, _dragEndMs - 300).toInt();
    widget.onChange?.call(widget.index, nextStart, _dragEndMs);
  }

  void _moveEndEdge(double dx) {
    final nextEnd = widget
        .msAtX(widget.left + widget.width + dx)
        .round()
        .clamp(_dragStartMs + 300, widget.totalMs.round()).toInt();
    widget.onChange?.call(widget.index, _dragStartMs, nextEnd);
  }

  Widget _edgeHandle(bool isStart) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onHorizontalDragStart: (_) => _beginDrag(),
      onHorizontalDragUpdate: (d) {
        _dx += d.delta.dx;
        if (isStart) {
          _moveStartEdge(_dx);
        } else {
          _moveEndEdge(_dx);
        }
      },
      onHorizontalDragEnd: (_) => widget.onDragEnd?.call(),
      onHorizontalDragCancel: () => widget.onDragEnd?.call(),
      child: Container(
        width: 16,
        color: Colors.transparent,
        alignment: Alignment.center,
        child: Container(
          width: 4,
          height: 18,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: widget.left,
      top: 0,
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          width: widget.width,
          height: 32,
          decoration: BoxDecoration(
            color: const Color(0xFF7C5CFC).withValues(alpha: 0.85),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: widget.selected
                  ? Colors.white
                  : Colors.transparent,
              width: 2,
            ),
          ),
          child: Row(
            children: [
              _edgeHandle(true),
              Expanded(
                // Only the middle area drags the body, so an edge drag
                // never also moves the block (the edge handles are
                // separate recognisers in the same row).
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragStart: (_) => _beginDrag(),
                  onHorizontalDragUpdate: (d) {
                    _dx += d.delta.dx;
                    _moveBody(_dx);
                  },
                  onHorizontalDragEnd: (_) => widget.onDragEnd?.call(),
                  onHorizontalDragCancel: () => widget.onDragEnd?.call(),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        widget.overlay.isVideo
                            ? Icons.video_collection_outlined
                            : Icons.image_outlined,
                        size: 14,
                        color: Colors.white,
                      ),
                      const SizedBox(width: 3),
                      Flexible(
                        child: Text(
                          widget.overlay.isVideo ? 'Video' : 'Image',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              _edgeHandle(false),
            ],
          ),
        ),
      ),
    );
  }
}
