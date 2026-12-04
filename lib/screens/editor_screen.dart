import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:video_player/video_player.dart';

import '../models/project.dart';
import '../services/ffmpeg_service.dart';
import '../services/project_store.dart';
import '../services/video_export.dart';
import '../theme.dart';
import '../widgets/timeline_widget.dart';
import '../widgets/tool_panels.dart';
import 'fullscreen_player.dart';

enum EditorTool { none, trim, split, filter, text, music, speed, sticker, fx }

const List<String> _stickerEmojis = <String>[
  '😂', '❤️', '🔥', '👍', '🎉', '😎', '✨', '💯', '⭐', '🌙',
  '👑', '🎵', '😍', '🤩', '💥', '🙌',
];

/// The VN-style editor: preview on top, timeline below, tool panels and a
/// bottom toolbar (Trim, Split, Filter, Text, Music, Speed, Sticker, FX).
class EditorScreen extends StatefulWidget {
  const EditorScreen({super.key, required this.project});

  final ProjectData project;

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen> {
  ProjectData get project => widget.project;

  VideoPlayerController? _controller;
  int _selectedClip = 0;
  EditorTool _activeTool = EditorTool.trim;
  bool _isPlaying = false;
  bool _muted = false;
  bool _overlaysVisible = true;
  double _playheadMs = 0;
  double _zoom = 1.0;
  String? _waveformPath;
  int? _selectedText;
  int? _selectedSticker;
  bool _exporting = false;
  bool _advancingClip = false;
  final TextEditingController _newTextController = TextEditingController();

  @override
  void initState() {
    super.initState();
    if (project.clips.isNotEmpty) {
      _loadClip(0);
      _refreshWaveform();
      _ensureThumbnails();
    }
  }

  @override
  void dispose() {
    _controller?.removeListener(_onControllerUpdate);
    _controller?.dispose();
    _newTextController.dispose();
    ProjectStore.save(project);
    super.dispose();
  }

  // ---- clip loading & playback -------------------------------------------

  double _clipStartMs(int index) {
    var start = 0.0;
    for (var i = 0; i < index; i++) {
      start += project.clips[i].outputMs;
    }
    return start;
  }

  Future<void> _loadClip(int index,
      {int startMs = 0, bool autoplay = false}) async {
    if (index < 0 || index >= project.clips.length) return;
    final old = _controller;
    if (old != null) {
      old.removeListener(_onControllerUpdate);
      await old.dispose();
    }
    final clip = project.clips[index];
    final controller = VideoPlayerController.file(File(clip.path));
    setState(() {
      _controller = controller;
      _selectedClip = index;
    });
    try {
      await controller.initialize();
      controller.addListener(_onControllerUpdate);
      await controller.setPlaybackSpeed(clip.speed);
      await controller.setVolume(_muted ? 0 : 1);
      final seekMs = startMs.clamp(clip.trimStartMs, clip.trimEndMs);
      await controller.seekTo(Duration(milliseconds: seekMs));
      if (autoplay || _isPlaying) {
        await controller.play();
        _isPlaying = true;
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open this video.')),
        );
      }
    }
  }

  void _onControllerUpdate() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final clip = project.clips[_selectedClip];
    final posMs = controller.value.position.inMilliseconds;
    // Reached the end of the trimmed clip: move to the next clip.
    // Defer the switch so we never dispose the controller from inside
    // its own listener, and guard against double-advance.
    if (posMs >= clip.trimEndMs - 120 && !_advancingClip) {
      _advancingClip = true;
      if (_selectedClip + 1 < project.clips.length) {
        final next = _selectedClip + 1;
        final autoplay = _isPlaying;
        Future.microtask(() async {
          await _loadClip(next, autoplay: autoplay);
          _advancingClip = false;
        });
      } else {
        controller.pause();
        _advancingClip = false;
        if (mounted) {
          setState(() {
            _isPlaying = false;
            _playheadMs = project.totalMs;
          });
        }
      }
      return;
    }
    final global = _clipStartMs(_selectedClip) +
        (posMs - clip.trimStartMs) / clip.speed;
    // Update the playhead ~10x a second; enough for the UI, cheap on CPU.
    if ((global - _playheadMs).abs() > 90) {
      if (mounted) setState(() => _playheadMs = global);
    }
  }

  Future<void> _seekToGlobal(double ms) async {
    final controller = _controller;
    if (project.clips.isEmpty) return;
    final target = ms.clamp(0.0, project.totalMs);
    var remaining = target;
    var index = 0;
    for (var i = 0; i < project.clips.length; i++) {
      if (remaining <= project.clips[i].outputMs || i == project.clips.length - 1) {
        index = i;
        break;
      }
      remaining -= project.clips[i].outputMs;
    }
    final clip = project.clips[index];
    final localMs = (clip.trimStartMs + remaining * clip.speed)
        .round()
        .clamp(clip.trimStartMs, clip.trimEndMs);
    if (index != _selectedClip || controller == null) {
      await _loadClip(index, startMs: localMs);
    } else {
      await controller.seekTo(Duration(milliseconds: localMs));
    }
    if (mounted) setState(() => _playheadMs = target);
  }

  Future<void> _togglePlay() async {
    final controller = _controller;
    if (controller == null || project.clips.isEmpty) return;
    if (_isPlaying) {
      await controller.pause();
      setState(() => _isPlaying = false);
    } else {
      if (_playheadMs >= project.totalMs - 100) {
        await _seekToGlobal(0);
      }
      // _seekToGlobal may have replaced the controller, so re-read it.
      await _controller?.play();
      if (mounted) setState(() => _isPlaying = true);
    }
  }

  Future<void> _save() => ProjectStore.save(project);

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  // ---- clip operations ----------------------------------------------------

  Future<void> _ensureThumbnails() async {
    for (final clip in project.clips) {
      if (clip.thumbnailPath == null ||
          !File(clip.thumbnailPath!).existsSync()) {
        final thumb = await FfmpegService.makeThumbnail(
          clip.path,
          (clip.durationMs / 2).round(),
        );
        if (thumb != null) {
          clip.thumbnailPath = thumb;
          if (mounted) setState(() {});
          await _save();
        }
      }
    }
  }

  Future<void> _refreshWaveform() async {
    if (project.clips.isEmpty) return;
    final path = await FfmpegService.makeWaveform(
      project.clips[_selectedClip].path,
    );
    if (mounted && path != null) setState(() => _waveformPath = path);
  }

  Future<void> _addClip() async {
    final picked = await ImagePicker().pickVideo(source: ImageSource.gallery);
    if (picked == null) return;
    final duration =
        await FfmpegService.getDurationMs(picked.path) ?? 0;
    if (duration <= 0) {
      _snack('Could not read that video.');
      return;
    }
    final clip = VideoClip(path: picked.path, durationMs: duration);
    clip.thumbnailPath = await FfmpegService.makeThumbnail(
      picked.path,
      (duration / 2).round(),
    );
    setState(() => project.clips.add(clip));
    await _save();
    _snack('Clip added.');
  }

  Future<void> _splitAtPlayhead() async {
    if (project.clips.isEmpty) return;
    final clip = project.clips[_selectedClip];
    final localOut = _playheadMs - _clipStartMs(_selectedClip);
    final sourceMs =
        (clip.trimStartMs + localOut * clip.speed).round();
    if (sourceMs <= clip.trimStartMs + 300 ||
        sourceMs >= clip.trimEndMs - 300) {
      _snack('Move the playhead inside the clip to split it.');
      return;
    }
    final second = VideoClip(
      path: clip.path,
      durationMs: clip.durationMs,
      trimStartMs: sourceMs,
      trimEndMs: clip.trimEndMs,
      speed: clip.speed,
      filterId: clip.filterId,
      thumbnailPath: clip.thumbnailPath,
    );
    setState(() {
      clip.trimEndMs = sourceMs;
      project.clips.insert(_selectedClip + 1, second);
    });
    await _save();
    await _loadClip(_selectedClip, startMs: clip.trimStartMs);
    _snack('Clip split.');
  }

  Future<void> _removeSelectedClip() async {
    if (project.clips.isEmpty) return;
    setState(() {
      project.clips.removeAt(_selectedClip);
      if (_selectedClip >= project.clips.length) {
        _selectedClip = project.clips.length - 1;
      }
      _playheadMs = 0;
    });
    await _save();
    if (project.clips.isEmpty) {
      final old = _controller;
      if (old != null) {
        old.removeListener(_onControllerUpdate);
        await old.dispose();
      }
      setState(() => _controller = null);
    } else {
      await _loadClip(_selectedClip.clamp(0, project.clips.length - 1));
      _refreshWaveform();
    }
  }

  // ---- music ---------------------------------------------------------------

  Future<void> _pickMusic() async {
    final status = await Permission.audio.request();
    if (status.isPermanentlyDenied) {
      _snack('Audio permission is off — pick a song from the file picker.');
    }
    final result = await FilePicker.platform.pickFiles(type: FileType.audio);
    if (result == null || result.files.single.path == null) return;
    setState(() {
      project.musicPath = result.files.single.path;
      project.musicName =
          result.files.single.name.replaceAll(RegExp(r'\.[^.]+$'), '');
    });
    await _save();
    _snack('Music added.');
  }

  // ---- export ---------------------------------------------------------------

  Future<void> _showExportSheet() async {
    if (project.clips.isEmpty) {
      _snack('Add a video clip first.');
      return;
    }
    var resolution = project.exportHeight;
    var progress = 0.0;
    var done = false;
    var failed = '';
    StateSetter? dialogSetState;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: EdivisonTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (context, setState) {
            dialogSetState = setState;
            return Padding(
              padding: EdgeInsets.only(
                left: 20,
                right: 20,
                top: 20,
                bottom: MediaQuery.of(context).viewInsets.bottom + 24,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const PanelTitle('Export video'),
                  const Text(
                    'The video is rendered on your phone with FFmpeg. '
                    '1080p takes longer on big videos — keep the app open.',
                    style: TextStyle(
                      color: EdivisonTheme.textMuted,
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      OptionChip(
                        label: '720p',
                        selected: resolution == 720,
                        onTap: () =>
                            setState(() => resolution = 720),
                      ),
                      const SizedBox(width: 10),
                      OptionChip(
                        label: '1080p',
                        selected: resolution == 1080,
                        onTap: () =>
                            setState(() => resolution = 1080),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  if (_exporting) ...[
                    LinearProgressIndicator(
                      value: done ? 1 : (progress == 0 ? null : progress),
                      backgroundColor: EdivisonTheme.track,
                      color: EdivisonTheme.accent,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      done
                          ? 'Saved to Gallery ✓'
                          : 'Exporting… ${(progress * 100).round()}%',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ],
                  if (failed.isNotEmpty) ...[
                    Text(
                      failed,
                      style: const TextStyle(
                        color: Colors.red,
                        fontSize: 13,
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      onPressed: _exporting
                          ? null
                          : () async {
                              project.exportHeight = resolution;
                              await _save();
                              setState(() {
                                _exporting = true;
                                progress = 0;
                                failed = '';
                              });
                              if (mounted) {
                                setState(() => _exporting = true);
                              }
                              try {
                                final file =
                                    await VideoExporter.export(
                                  project,
                                  onProgress: (p) {
                                    progress = p;
                                    dialogSetState?.call(() {});
                                  },
                                  onWarning: (w) {
                                    if (mounted) _snack(w);
                                  },
                                );
                                try {
                                  await Gal.putVideo(file.path);
                                } catch (_) {
                                  // Gallery save failed — the file still
                                  // exists in the app's temp folder.
                                  if (mounted) {
                                    _snack(
                                      'Exported, but could not save to '
                                      'Gallery. File: ${file.path}',
                                    );
                                  }
                                }
                                dialogSetState?.call(() {
                                  done = true;
                                });
                              } on ExportException catch (e) {
                                dialogSetState?.call(() {
                                  failed = e.message;
                                });
                              } catch (e) {
                                dialogSetState?.call(() {
                                  failed = 'Export failed: $e';
                                });
                              } finally {
                                if (mounted) {
                                  setState(() => _exporting = false);
                                }
                              }
                            },
                      icon: const Icon(Icons.ios_share),
                      label: Text(_exporting ? 'Exporting…' : 'Export'),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
    if (mounted) setState(() => _exporting = false);
  }

  // ---- UI ------------------------------------------------------------------

  String _fmt(double ms) {
    final total = (ms / 1000).round();
    final m = total ~/ 60;
    final s = total % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final clip = project.clips.isEmpty
        ? null
        : project.clips[_selectedClip.clamp(0, project.clips.length - 1)];
    final filter =
        clip == null ? FilterPreset.all.first : FilterPreset.byId(clip.filterId);

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: EdivisonTheme.accent,
                borderRadius: BorderRadius.circular(9),
              ),
              alignment: Alignment.center,
              child: const Text(
                'E',
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w800,
                  fontSize: 19,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Edivison', style: TextStyle(fontSize: 17)),
                  Text(
                    '${project.name} — Edit',
                    style: const TextStyle(
                      fontSize: 12,
                      color: EdivisonTheme.textMuted,
                      fontWeight: FontWeight.normal,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.ios_share),
            tooltip: 'Export',
            onPressed: _showExportSheet,
          ),
        ],
      ),
      body: project.clips.isEmpty
          ? _emptyState()
          : Column(
              children: [
                _previewArea(filter),
                const SizedBox(height: 10),
                _timelineHeader(),
                TimelineWidget(
                  project: project,
                  selectedClip: _selectedClip,
                  onSelectClip: (i) async {
                    await _loadClip(i);
                    _refreshWaveform();
                    if (mounted) {
                      setState(() {
                        _playheadMs = _clipStartMs(i);
                      });
                    }
                  },
                  onAddClip: _addClip,
                  onSeek: _seekToGlobal,
                  playheadMs: _playheadMs,
                  waveformPath: _waveformPath,
                  zoom: _zoom,
                ),
                const SizedBox(height: 6),
                if (_activeTool != EditorTool.none)
                  Expanded(child: _toolPanel(clip)),
                _toolbar(),
                const SizedBox(height: 8),
              ],
            ),
    );
  }

  Widget _emptyState() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(
            Icons.movie_creation_outlined,
            size: 64,
            color: EdivisonTheme.textMuted,
          ),
          const SizedBox(height: 16),
          const Text(
            'No clips yet',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          const Text(
            'Add a video from your gallery to start editing.',
            style: TextStyle(color: EdivisonTheme.textMuted),
          ),
          const SizedBox(height: 20),
          ElevatedButton.icon(
            onPressed: _addClip,
            icon: const Icon(Icons.add),
            label: const Text('Add video'),
          ),
        ],
      ),
    );
  }

  Widget _previewArea(FilterPreset filter) {
    final controller = _controller;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final previewWidth = constraints.maxWidth;
          final previewHeight = previewWidth * 9 / 16;
          final scale = previewHeight / 1080.0;
          return SizedBox(
            width: previewWidth,
            height: previewHeight,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Container(
                color: Colors.black,
                child: Stack(
                  children: [
                    if (controller != null &&
                        controller.value.isInitialized)
                      Positioned.fill(
                        child: ColorFiltered(
                          colorFilter: ColorFilter.matrix(
                            filter.previewMatrix,
                          ),
                          child: AspectRatio(
                            aspectRatio: controller.value.aspectRatio,
                            child: VideoPlayer(controller),
                          ),
                        ),
                      )
                    else
                      const Center(
                        child: CircularProgressIndicator(
                          color: EdivisonTheme.accent,
                        ),
                      ),
                    if (_overlaysVisible) ...[
                      ..._textOverlays(previewWidth, previewHeight, scale),
                      ..._stickerOverlays(previewWidth, previewHeight, scale),
                    ],
                    // "Previewing" pill, like the VN mockup.
                    Positioned(
                      top: 10,
                      right: 10,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.85),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.play_arrow,
                              size: 14,
                              color: EdivisonTheme.accentDark,
                            ),
                            SizedBox(width: 3),
                            Text(
                              'Previewing',
                              style: TextStyle(
                                fontSize: 12,
                                color: EdivisonTheme.accentDark,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    // Bottom control bar.
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black.withValues(alpha: 0),
                              Colors.black.withValues(alpha: 0.65),
                            ],
                          ),
                        ),
                        child: Row(
                          children: [
                            IconButton(
                              icon: Icon(
                                _isPlaying
                                    ? Icons.pause
                                    : Icons.play_arrow,
                                color: Colors.white,
                              ),
                              onPressed: _togglePlay,
                            ),
                            Text(
                              '${_fmt(_playheadMs)} / ${_fmt(project.totalMs)}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                              ),
                            ),
                            const Spacer(),
                            IconButton(
                              icon: Icon(
                                _muted
                                    ? Icons.volume_off
                                    : Icons.volume_up,
                                color: Colors.white,
                                size: 20,
                              ),
                              onPressed: () async {
                                setState(() => _muted = !_muted);
                                await _controller
                                    ?.setVolume(_muted ? 0 : 1);
                              },
                            ),
                            IconButton(
                              icon: const Icon(
                                Icons.fullscreen,
                                color: Colors.white,
                                size: 20,
                              ),
                              onPressed: () {
                                final clip =
                                    project.clips[_selectedClip];
                                final local = (_controller
                                            ?.value
                                            .position
                                            .inMilliseconds ??
                                        clip.trimStartMs)
                                    .clamp(
                                      clip.trimStartMs,
                                      clip.trimEndMs,
                                    );
                                Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder: (_) => FullscreenPlayer(
                                      path: clip.path,
                                      startMs: local,
                                    ),
                                  ),
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  List<Widget> _textOverlays(
      double width, double height, double scale) {
    final widgets = <Widget>[];
    for (var i = 0; i < project.texts.length; i++) {
      final item = project.texts[i];
      final visible = _playheadMs >= item.startMs &&
          (item.endMs <= 0 || _playheadMs <= item.endMs);
      if (!visible) continue;
      final selected = _selectedText == i;
      widgets.add(
        Positioned(
          left: item.x * width - 60,
          top: item.y * height - 16,
          child: GestureDetector(
            onTap: () => setState(() {
              _selectedText = i;
              _selectedSticker = null;
              _activeTool = EditorTool.text;
            }),
            onPanUpdate: (d) {
              setState(() {
                item.x = (item.x + d.delta.dx / width).clamp(0.0, 1.0);
                item.y = (item.y + d.delta.dy / height).clamp(0.0, 1.0);
              });
            },
            onPanEnd: (_) => _save(),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: 8,
                vertical: 4,
              ),
              decoration: BoxDecoration(
                border: selected
                    ? Border.all(color: EdivisonTheme.accent, width: 1.5)
                    : null,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                item.text,
                style: TextStyle(
                  color: Color(item.color),
                  fontSize: math.max(12.0, item.fontSize * scale),
                  fontWeight: FontWeight.w700,
                  shadows: const [
                    Shadow(
                      color: Colors.black54,
                      blurRadius: 4,
                      offset: Offset(1, 1),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    return widgets;
  }

  List<Widget> _stickerOverlays(
      double width, double height, double scale) {
    final widgets = <Widget>[];
    for (var i = 0; i < project.stickers.length; i++) {
      final item = project.stickers[i];
      final visible = _playheadMs >= item.startMs &&
          (item.endMs <= 0 || _playheadMs <= item.endMs);
      if (!visible) continue;
      final selected = _selectedSticker == i;
      widgets.add(
        Positioned(
          left: item.x * width - 30 * scale * 2,
          top: item.y * height - 30 * scale * 2,
          child: GestureDetector(
            onTap: () => setState(() {
              _selectedSticker = i;
              _selectedText = null;
              _activeTool = EditorTool.sticker;
            }),
            onPanUpdate: (d) {
              setState(() {
                item.x = (item.x + d.delta.dx / width).clamp(0.0, 1.0);
                item.y = (item.y + d.delta.dy / height).clamp(0.0, 1.0);
              });
            },
            onPanEnd: (_) => _save(),
            child: Container(
              decoration: BoxDecoration(
                border: selected
                    ? Border.all(color: EdivisonTheme.accent, width: 1.5)
                    : null,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                item.emoji,
                style: TextStyle(fontSize: item.size * scale),
              ),
            ),
          ),
        ),
      );
    }
    return widgets;
  }

  Widget _timelineHeader() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          const Text(
            'Timeline',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
          ),
          const Spacer(),
          IconButton(
            icon: const Icon(Icons.zoom_in, size: 20),
            color: EdivisonTheme.textMuted,
            tooltip: 'Zoom timeline',
            onPressed: () => setState(() {
              _zoom = _zoom == 1.0 ? 1.7 : 1.0;
            }),
          ),
          IconButton(
            icon: Icon(
              _overlaysVisible ? Icons.layers : Icons.layers_outlined,
              size: 20,
            ),
            color: EdivisonTheme.textMuted,
            tooltip: 'Show / hide text & stickers',
            onPressed: () =>
                setState(() => _overlaysVisible = !_overlaysVisible),
          ),
        ],
      ),
    );
  }

  Widget _toolbar() {
    final tools = <(EditorTool, IconData, String)>[
      (EditorTool.trim, Icons.content_cut, 'Trim'),
      (EditorTool.split, Icons.call_split, 'Split'),
      (EditorTool.filter, Icons.auto_awesome, 'Filter'),
      (EditorTool.text, Icons.text_fields, 'Text'),
      (EditorTool.music, Icons.music_note, 'Music'),
      (EditorTool.speed, Icons.speed, 'Speed'),
      (EditorTool.sticker, Icons.emoji_emotions_outlined, 'Sticker'),
      (EditorTool.fx, Icons.blur_on, 'FX'),
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Container(
        decoration: BoxDecoration(
          color: EdivisonTheme.surface,
          borderRadius: BorderRadius.circular(22),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.06),
              blurRadius: 10,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final (tool, icon, label) in tools)
                ToolButton(
                  icon: icon,
                  label: label,
                  active: _activeTool == tool,
                  onTap: () {
                    if (tool == EditorTool.split) {
                      _splitAtPlayhead();
                      return;
                    }
                    setState(() {
                      _activeTool =
                          _activeTool == tool ? EditorTool.none : tool;
                    });
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _toolPanel(VideoClip? clip) {
    if (_activeTool == EditorTool.none || clip == null) {
      return const SizedBox.shrink();
    }
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: EdivisonTheme.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: SingleChildScrollView(child: _panelContent(clip)),
    );
  }

  Widget _panelContent(VideoClip clip) {
    switch (_activeTool) {
      case EditorTool.trim:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const PanelTitle('Trim clip'),
            Text(
              'Keep ${_fmt(clip.trimStartMs.toDouble())} — '
              '${_fmt(clip.trimEndMs.toDouble())} '
              'of ${_fmt(clip.durationMs.toDouble())}',
              style: const TextStyle(
                color: EdivisonTheme.textMuted,
                fontSize: 13,
              ),
            ),
            RangeSlider(
              values: RangeValues(
                clip.trimStartMs.toDouble(),
                clip.trimEndMs.toDouble(),
              ),
              min: 0,
              max: clip.durationMs.toDouble(),
              divisions:
                  (clip.durationMs / 100).round().clamp(1, 1000).toInt(),
              labels: RangeLabels(
                _fmt(clip.trimStartMs.toDouble()),
                _fmt(clip.trimEndMs.toDouble()),
              ),
              onChanged: (values) {
                if (values.end - values.start < 300) return;
                setState(() {
                  clip.trimStartMs = values.start.round();
                  clip.trimEndMs = values.end.round();
                });
              },
              onChangeEnd: (_) async {
                await _save();
                await _seekToGlobal(_clipStartMs(_selectedClip));
              },
            ),
            Row(
              children: [
                OutlinedButton.icon(
                  onPressed: _splitAtPlayhead,
                  icon: const Icon(Icons.call_split, size: 18),
                  label: const Text('Split at playhead'),
                ),
                const SizedBox(width: 10),
                OutlinedButton.icon(
                  onPressed: project.clips.length > 1
                      ? _removeSelectedClip
                      : null,
                  icon: const Icon(Icons.delete_outline, size: 18),
                  label: const Text('Delete clip'),
                ),
              ],
            ),
          ],
        );

      case EditorTool.filter:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const PanelTitle('Filter — applies to this clip'),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final preset in FilterPreset.all)
                  OptionChip(
                    label: preset.name,
                    selected: clip.filterId == preset.id,
                    onTap: () async {
                      setState(() => clip.filterId = preset.id);
                      await _save();
                    },
                  ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'The preview shows an approximation — the real filter is '
              'applied when you export.',
              style: TextStyle(
                color: EdivisonTheme.textMuted,
                fontSize: 12,
              ),
            ),
          ],
        );

      case EditorTool.text:
        return _textPanel();

      case EditorTool.music:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const PanelTitle('Music'),
            if (project.musicPath == null)
              OutlinedButton.icon(
                onPressed: _pickMusic,
                icon: const Icon(Icons.music_note),
                label: const Text('Add music from device'),
              )
            else ...[
              Row(
                children: [
                  const Icon(
                    Icons.music_note,
                    color: EdivisonTheme.accent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      project.musicName ?? 'Song',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () async {
                      setState(() {
                        project.musicPath = null;
                        project.musicName = null;
                      });
                      await _save();
                    },
                  ),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                'Music volume',
                style: TextStyle(fontSize: 13),
              ),
              Slider(
                value: project.musicVolume,
                min: 0,
                max: 1,
                onChanged: (v) =>
                    setState(() => project.musicVolume = v),
                onChangeEnd: (_) => _save(),
              ),
            ],
          ],
        );

      case EditorTool.speed:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const PanelTitle('Speed — this clip'),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final speed in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
                  OptionChip(
                    label: '${speed}x',
                    selected: clip.speed == speed,
                    onTap: () async {
                      setState(() => clip.speed = speed);
                      await _controller?.setPlaybackSpeed(speed);
                      await _save();
                    },
                  ),
              ],
            ),
          ],
        );

      case EditorTool.sticker:
        return _stickerPanel();

      case EditorTool.fx:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const PanelTitle('Transitions & export'),
            const Text('Transition between clips',
                style: TextStyle(fontSize: 13)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                OptionChip(
                  label: 'None',
                  selected:
                      project.transition == TransitionType.none,
                  onTap: () async {
                    setState(
                      () => project.transition = TransitionType.none,
                    );
                    await _save();
                  },
                ),
                OptionChip(
                  label: 'Fade',
                  selected:
                      project.transition == TransitionType.fade,
                  onTap: () async {
                    setState(
                      () => project.transition = TransitionType.fade,
                    );
                    await _save();
                  },
                ),
              ],
            ),
            const SizedBox(height: 14),
            const Text('Export quality',
                style: TextStyle(fontSize: 13)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                OptionChip(
                  label: '720p',
                  selected: project.exportHeight == 720,
                  onTap: () async {
                    setState(() => project.exportHeight = 720);
                    await _save();
                  },
                ),
                OptionChip(
                  label: '1080p',
                  selected: project.exportHeight == 1080,
                  onTap: () async {
                    setState(() => project.exportHeight = 1080);
                    await _save();
                  },
                ),
              ],
            ),
          ],
        );

      case EditorTool.split:
      case EditorTool.none:
        return const SizedBox.shrink();
    }
  }

  Widget _textPanel() {
    final controller = _newTextController;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const PanelTitle('Text on video'),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: controller,
                decoration: const InputDecoration(
                  hintText: 'Type something…',
                  border: OutlineInputBorder(),
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            ElevatedButton(
              onPressed: () async {
                final text = controller.text.trim();
                if (text.isEmpty) return;
                final start = _playheadMs.round();
                setState(() {
                  project.texts.add(TextOverlay(
                    text: text,
                    startMs: start,
                    endMs: (start + 3000)
                        .clamp(0, project.totalMs.round()),
                  ));
                  _selectedText = project.texts.length - 1;
                });
                await _save();
                controller.clear();
              },
              child: const Text('Add'),
            ),
          ],
        ),
        if (_selectedText != null &&
            _selectedText! < project.texts.length) ...[
          const SizedBox(height: 12),
          Text(
            'Selected: "${project.texts[_selectedText!].text}"',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          const Text('Drag it on the preview to move it.',
              style: TextStyle(
                color: EdivisonTheme.textMuted,
                fontSize: 12,
              )),
          Row(
            children: [
              const Text('Size', style: TextStyle(fontSize: 13)),
              Expanded(
                child: Slider(
                  value: project.texts[_selectedText!].fontSize,
                  min: 24,
                  max: 96,
                  onChanged: (v) => setState(
                    () => project.texts[_selectedText!].fontSize = v,
                  ),
                  onChangeEnd: (_) => _save(),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline),
                onPressed: () async {
                  setState(() {
                    project.texts.removeAt(_selectedText!);
                    _selectedText = null;
                  });
                  await _save();
                },
              ),
            ],
          ),
        ],
        if (project.texts.isNotEmpty) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            children: [
              for (var i = 0; i < project.texts.length; i++)
                OptionChip(
                  label: project.texts[i].text,
                  selected: _selectedText == i,
                  onTap: () => setState(() => _selectedText = i),
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _stickerPanel() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const PanelTitle('Stickers — tap to add'),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final emoji in _stickerEmojis)
              GestureDetector(
                onTap: () async {
                  final start = _playheadMs.round();
                  setState(() {
                    project.stickers.add(StickerItem(
                      emoji: emoji,
                      startMs: start,
                      endMs: (start + 3000)
                          .clamp(0, project.totalMs.round()),
                    ));
                    _selectedSticker = project.stickers.length - 1;
                  });
                  await _save();
                },
                child: Text(
                  emoji,
                  style: const TextStyle(fontSize: 30),
                ),
              ),
          ],
        ),
        if (_selectedSticker != null &&
            _selectedSticker! < project.stickers.length) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              const Text('Size', style: TextStyle(fontSize: 13)),
              Expanded(
                child: Slider(
                  value: project.stickers[_selectedSticker!].size,
                  min: 60,
                  max: 240,
                  onChanged: (v) => setState(
                    () => project.stickers[_selectedSticker!].size = v,
                  ),
                  onChangeEnd: (_) => _save(),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline),
                onPressed: () async {
                  setState(() {
                    project.stickers.removeAt(_selectedSticker!);
                    _selectedSticker = null;
                  });
                  await _save();
                },
              ),
            ],
          ),
          const Text('Drag the sticker on the preview to move it.',
              style: TextStyle(
                color: EdivisonTheme.textMuted,
                fontSize: 12,
              )),
        ],
      ],
    );
  }
}
