import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audioplayers/audioplayers.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/project.dart';
import '../services/export_foreground.dart';
import '../services/media_service.dart';
import '../services/project_store.dart';
import '../services/undo_stack.dart';
import '../services/hardware_export.dart';
import '../services/waveform_service.dart';
import '../theme.dart';
import '../widgets/timeline_widget.dart';
import '../widgets/tool_panels.dart';
import 'fullscreen_player.dart';

enum EditorTool {
  none,
  trim,
  split,
  filter,
  text,
  music,
  speed,
  sticker,
  overlay,
  fx,
  canvas,
}

const List<String> _stickerEmojis = <String>[
  '😂', '❤️', '🔥', '👍', '🎉', '😎', '✨', '💯', '⭐', '🌙',
  '👑', '🎵', '😍', '🤩', '💥', '🙌',
];

const List<Color> _textColors = <Color>[
  Colors.white,
  Colors.black,
  Colors.yellow,
  Colors.orange,
  Colors.red,
  Colors.pink,
  Colors.green,
  Colors.cyan,
  Colors.blue,
  Colors.purple,
];

const List<String> _textFonts = <String>[
  'Roboto',
  'DejaVuSans',
  'NotoSansDevanagari',
];

const List<String> _textAnimations = <String>[
  'none',
  'fade',
  'slideUp',
  'slideLeft',
  'pop',
  'typewriter',
];

/// The VN-style editor: preview on top, timeline below, tool panels and a
/// bottom toolbar (Trim, Split, Filter, Text, Music, Speed, Sticker, FX,
/// Canvas).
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
  Map<int, String?> _waveformPaths = <int, String?>{};
  Map<int, List<String>> _filmstrips = <int, List<String>>{};
  int? _selectedText;
  int? _selectedSticker;
  int? _selectedOverlay;
  // First-frame thumbnails for video overlays in the preview, keyed by
  // overlay path (video overlays are shown as a still in the preview;
  // the export still composites the full moving video).
  final Map<String, String?> _overlayThumbs = <String, String?>{};
  final Set<String> _overlayThumbPending = <String>{};
  int? _activeKfText;
  int? _activeKfSticker;
  bool _exporting = false;
  bool _advancingClip = false;
  bool _clipLoadFailed = false;

  // Reverse preview: video_player cannot play backwards, so a reversed
  // clip is previewed by stepping the position backwards on a timer
  // while the controller stays paused (see _startReversePreview).
  Timer? _reverseTimer;
  bool _reversePreviewActive = false;
  bool _reverseSeekInFlight = false;
  int _reversePosMs = 0;
  final TextEditingController _newTextController = TextEditingController();
  final UndoStack _undoStack = UndoStack();

  // Preview audio: one player per audible track (music, voiceover, detached
  // audio tracks), all driven from the global playhead.
  final AudioPlayer _musicPlayer = AudioPlayer();
  final AudioPlayer _voiceoverPlayer = AudioPlayer();
  final List<AudioPlayer> _trackPlayers = <AudioPlayer>[];
  String? _musicSourcePath;
  String? _voiceoverSourcePath;
  final AudioRecorder _recorder = AudioRecorder();
  bool _recording = false;

  @override
  void initState() {
    super.initState();
    if (project.clips.isNotEmpty) {
      _loadClip(0);
      _refreshWaveforms();
      _ensureThumbnails();
    }
  }

  @override
  void dispose() {
    _stopReversePreview();
    _controller?.removeListener(_onControllerUpdate);
    _controller?.dispose();
    _musicPlayer.dispose();
    _voiceoverPlayer.dispose();
    for (final p in _trackPlayers) {
      p.dispose();
    }
    _recorder.dispose();
    _newTextController.dispose();
    ProjectStore.save(project);
    super.dispose();
  }

  // ---- undo / redo ---------------------------------------------------------

  void _pushUndo() => _undoStack.push(project);

  Future<void> _applySnapshotAndReload(String snapshot) async {
    UndoStack.restoreInto(project, snapshot);
    _selectedClip = project.clips.isEmpty
        ? 0
        : _selectedClip.clamp(0, project.clips.length - 1);
    _selectedText = null;
    _selectedSticker = null;
    _selectedOverlay = null;
    _activeKfText = null;
    _activeKfSticker = null;
    _playheadMs = 0;
    _musicSourcePath = null;
    _voiceoverSourcePath = null;
    await _save();
    if (project.clips.isNotEmpty) {
      await _loadClip(_selectedClip);
      _refreshWaveforms();
      _ensureThumbnails();
    }
    if (mounted) setState(() {});
  }

  Future<void> _doUndo() async {
    final snapshot = _undoStack.undo(project.toJsonString());
    if (snapshot == null) {
      _snack('Nothing to undo.');
      return;
    }
    await _applySnapshotAndReload(snapshot);
  }

  Future<void> _doRedo() async {
    final snapshot = _undoStack.redo(project.toJsonString());
    if (snapshot == null) {
      _snack('Nothing to redo.');
      return;
    }
    await _applySnapshotAndReload(snapshot);
  }

  // ---- clip loading & playback -------------------------------------------

  double _clipStartMs(int index) {
    var start = 0.0;
    for (var i = 0; i < index; i++) {
      start += project.clips[i].outputMs;
    }
    return start;
  }

  /// Effective preview speed for the selected clip at the current playhead:
  /// the speed segment covering the playhead wins, else the clip speed.
  /// The playhead's output position is mapped back to a source offset
  /// through the segments (not `localOut * clip.speed`, which is only
  /// correct for uniform speed).
  double _effectiveSpeed() {
    final clip = project.clips[_selectedClip];
    if (clip.speedSegments.isEmpty) return clip.speed;
    final localOut = _playheadMs - _clipStartMs(_selectedClip);
    final srcMs = clip.sourceMsAtOutput(localOut).round();
    for (final seg in clip.speedSegments) {
      if (srcMs >= seg.startMs && srcMs < seg.endMs) return seg.speed;
    }
    return clip.speed;
  }

  Future<void> _loadClip(int index,
      {int startMs = 0, bool autoplay = false}) async {
    if (index < 0 || index >= project.clips.length) return;
    _stopReversePreview();
    final clip = project.clips[index];
    final controller = VideoPlayerController.file(File(clip.path));
    // P0-12: only assign the controller after initialize() succeeds, so a
    // broken clip shows an error state with Retry instead of spinning.
    try {
      await controller.initialize();
    } catch (_) {
      await controller.dispose();
      // Drop the previous clip's controller too, so the preview shows the
      // error state with Retry instead of a stale clip.
      final old = _controller;
      if (old != null) {
        old.removeListener(_onControllerUpdate);
        await old.dispose();
      }
      if (mounted) {
        setState(() {
          _clipLoadFailed = true;
          _controller = null;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open this video.')),
        );
      }
      return;
    }
    final old = _controller;
    if (old != null) {
      old.removeListener(_onControllerUpdate);
      await old.dispose();
    }
    if (mounted) {
      setState(() {
        _controller = controller;
        _selectedClip = index;
        _clipLoadFailed = false;
      });
    } else {
      _controller = controller;
      _selectedClip = index;
      _clipLoadFailed = false;
    }
    controller.addListener(_onControllerUpdate);
    await controller.setPlaybackSpeed(clip.speed);
    await controller.setVolume(
      _muted ? 0 : (clip.muted ? 0 : clip.volume),
    );
    final seekMs = startMs.clamp(clip.trimStartMs, clip.trimEndMs);
    await controller.seekTo(Duration(milliseconds: seekMs));
    if (autoplay || _isPlaying) {
      if (clip.reverse) {
        await _startReversePreview();
      } else {
        await controller.play();
        _isPlaying = true;
      }
    }
  }

  void _onControllerUpdate() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final clip = project.clips[_selectedClip];
    final posMs = controller.value.position.inMilliseconds;
    // Reached the end of the trimmed clip: move to the next clip.
    // Skipped while the reverse preview is driving the position
    // backwards (it starts at trimEndMs, which would trip this check).
    if (posMs >= clip.trimEndMs - 120 &&
        !_advancingClip &&
        !_reversePreviewActive) {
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
        _pauseAllAudio();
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
        clip.outputMsAtSource(posMs - clip.trimStartMs);
    // Speed segments: keep the preview speed in step with the segment
    // under the playhead.
    if (clip.speedSegments.isNotEmpty && !_reversePreviewActive) {
      final want = _effectiveSpeed();
      if ((controller.value.playbackSpeed - want).abs() > 0.01) {
        controller.setPlaybackSpeed(want);
      }
    }
    if ((global - _playheadMs).abs() > 90) {
      if (mounted) setState(() => _playheadMs = global);
    }
  }

  Future<void> _seekToGlobal(double ms) async {
    final controller = _controller;
    if (project.clips.isEmpty) return;
    if (_reversePreviewActive) {
      // Scrubbing stops backwards playback; the user takes over.
      _stopReversePreview();
      _isPlaying = false;
    }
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
    final localMs = (clip.trimStartMs + clip.sourceMsAtOutput(remaining))
        .round()
        .clamp(clip.trimStartMs, clip.trimEndMs);
    if (index != _selectedClip || controller == null) {
      await _loadClip(index, startMs: localMs);
    } else {
      await controller.seekTo(Duration(milliseconds: localMs));
    }
    if (mounted) setState(() => _playheadMs = target);
    await _syncAudio(playing: _isPlaying);
  }

  Future<void> _togglePlay() async {
    final controller = _controller;
    if (controller == null || project.clips.isEmpty) return;
    if (_isPlaying) {
      _stopReversePreview();
      await controller.pause();
      await _pauseAllAudio();
      setState(() => _isPlaying = false);
    } else {
      if (_playheadMs >= project.totalMs - 100) {
        await _seekToGlobal(0);
      }
      if (project.clips[_selectedClip].reverse) {
        await _startReversePreview();
        return;
      }
      await _controller?.play();
      if (mounted) setState(() => _isPlaying = true);
      await _syncAudio(playing: true);
    }
  }

  /// Preview a reversed clip backwards. video_player has no negative
  /// playback speed, so the controller stays paused and a timer steps
  /// the position backwards (~180 ms every 120 ms, i.e. ~1.5x reverse,
  /// which keeps stepping visibly ahead of seek latency). Each seek
  /// fires [_onControllerUpdate], which moves the playhead — the normal
  /// advance logic is paused while this is active (see the
  /// `_reversePreviewActive` guards there). Clip audio stays paused:
  /// it would play forwards and fight the backwards picture.
  Future<void> _startReversePreview() async {
    final controller = _controller;
    if (controller == null || project.clips.isEmpty) return;
    final clip = project.clips[_selectedClip];
    if (!clip.reverse) return;
    _stopReversePreview();
    await controller.pause();
    await _pauseAllAudio();
    _reversePosMs = controller.value.position.inMilliseconds
        .clamp(clip.trimStartMs, clip.trimEndMs);
    if (_reversePosMs <= clip.trimStartMs + 200) {
      // Nothing left to play backwards — start from the clip end, which
      // is where the reversed clip begins.
      _reversePosMs = clip.trimEndMs;
      await controller.seekTo(Duration(milliseconds: _reversePosMs));
    }
    _reversePreviewActive = true;
    if (mounted) setState(() => _isPlaying = true);
    _reverseTimer =
        Timer.periodic(const Duration(milliseconds: 120), (_) async {
      if (!_reversePreviewActive || _reverseSeekInFlight) return;
      final c = _controller;
      if (c == null ||
          !mounted ||
          project.clips.isEmpty ||
          _selectedClip >= project.clips.length) {
        _stopReversePreview();
        return;
      }
      final cl = project.clips[_selectedClip];
      _reversePosMs -= 180;
      _reverseSeekInFlight = true;
      if (_reversePosMs <= cl.trimStartMs) {
        _reversePosMs = cl.trimStartMs;
        await c.seekTo(Duration(milliseconds: _reversePosMs));
        _reverseSeekInFlight = false;
        _stopReversePreview();
        if (mounted) setState(() => _isPlaying = false);
        return;
      }
      await c.seekTo(Duration(milliseconds: _reversePosMs));
      _reverseSeekInFlight = false;
    });
  }

  void _stopReversePreview() {
    _reverseTimer?.cancel();
    _reverseTimer = null;
    _reversePreviewActive = false;
    _reverseSeekInFlight = false;
  }

  Future<void> _save() => ProjectStore.save(project);

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  // ---- preview audio (P0-3) ------------------------------------------------

  Future<void> _ensureTrackPlayers() async {
    while (_trackPlayers.length < project.audioTracks.length) {
      _trackPlayers.add(AudioPlayer());
    }
    while (_trackPlayers.length > project.audioTracks.length) {
      await _trackPlayers.removeLast().dispose();
    }
  }

  /// Seek one player to [positionMs] (clamped >= 0) and play/pause it.
  /// When [positionMs] is null the track is not audible at this playhead
  /// position, so it is paused.
  Future<void> _drivePlayer(
    AudioPlayer player,
    String path,
    String? currentSource,
    int? positionMs,
    double volume,
    bool playing,
  ) async {
    if (positionMs == null) {
      await player.pause();
      return;
    }
    if (currentSource != path) {
      try {
        await player.setSourceDeviceFile(path);
      } catch (_) {
        return;
      }
    }
    await player.setVolume(volume.clamp(0.0, 1.0));
    try {
      await player.seek(Duration(milliseconds: positionMs));
    } catch (_) {}
    if (playing) {
      await player.resume();
    } else {
      await player.pause();
    }
  }

  /// Sync music / voiceover / detached-audio players to the global playhead.
  Future<void> _syncAudio({required bool playing}) async {
    if (project.musicPath != null) {
      final pos = _playheadMs - project.musicOffsetMs + project.musicTrimStartMs;
      await _drivePlayer(
        _musicPlayer,
        project.musicPath!,
        _musicSourcePath,
        pos < 0 ? null : pos.round(),
        project.musicVolume,
        playing,
      );
      _musicSourcePath = project.musicPath;
    } else {
      await _musicPlayer.pause();
      _musicSourcePath = null;
    }
    if (project.voiceoverPath != null) {
      await _drivePlayer(
        _voiceoverPlayer,
        project.voiceoverPath!,
        _voiceoverSourcePath,
        _playheadMs.round(),
        project.voiceoverVolume,
        playing,
      );
      _voiceoverSourcePath = project.voiceoverPath;
    } else {
      await _voiceoverPlayer.pause();
      _voiceoverSourcePath = null;
    }
    await _ensureTrackPlayers();
    for (var i = 0; i < project.audioTracks.length; i++) {
      final track = project.audioTracks[i];
      final pos = _playheadMs - track.startMs + track.trimStartMs;
      final inRange = pos >= 0 &&
          (track.trimEndMs <= 0 || pos <= track.trimEndMs);
      await _drivePlayer(
        _trackPlayers[i],
        track.path,
        null, // re-seek every sync: tracks are short and positions move
        inRange ? pos.round() : null,
        track.volume,
        playing,
      );
    }
  }

  Future<void> _pauseAllAudio() async {
    await _musicPlayer.pause();
    await _voiceoverPlayer.pause();
    for (final p in _trackPlayers) {
      await p.pause();
    }
  }

  Future<void> _stopAllAudio() async {
    await _musicPlayer.stop();
    await _voiceoverPlayer.stop();
    for (final p in _trackPlayers) {
      await p.stop();
    }
    _musicSourcePath = null;
    _voiceoverSourcePath = null;
  }

  // ---- clip operations ----------------------------------------------------

  Future<void> _ensureThumbnails() async {
    for (var i = 0; i < project.clips.length; i++) {
      final clip = project.clips[i];
      if (clip.thumbnailPath == null ||
          !File(clip.thumbnailPath!).existsSync()) {
        final thumb = await MediaService.makeThumbnail(
          clip.path,
          (clip.durationMs / 2).round(),
        );
        if (thumb != null) {
          clip.thumbnailPath = thumb;
          if (mounted) setState(() {});
          await _save();
        }
      }
      // Filmstrip: frames at 25/50/75% of the trimmed range.
      final frames = <String>[];
      final span = clip.trimEndMs - clip.trimStartMs;
      for (final frac in <double>[0.25, 0.5, 0.75]) {
        final at = clip.trimStartMs + (span * frac).round();
        final thumb = await MediaService.makeThumbnail(clip.path, at);
        if (thumb != null) frames.add(thumb);
      }
      if (frames.isNotEmpty && mounted) {
        setState(() => _filmstrips[i] = frames);
      }
    }
  }

  Future<void> _refreshWaveforms() async {
    final paths = await WaveformService.waveformsFor(project);
    if (mounted) setState(() => _waveformPaths = paths);
  }

  Future<void> _addClip() async {
    final picked = await ImagePicker().pickVideo(source: ImageSource.gallery);
    if (picked == null) return;
    // Copy into app storage so the project survives gallery/cache cleanup.
    var videoPath = picked.path;
    try {
      videoPath = await ProjectStore.copyMediaToAppStorage(picked.path);
    } catch (_) {
      // Fall back to the picked path if the copy fails.
    }
    final duration = await MediaService.getDurationMs(videoPath) ?? 0;
    if (duration <= 0) {
      _snack('Could not read that video.');
      return;
    }
    _pushUndo();
    final clip = VideoClip(path: videoPath, durationMs: duration);
    clip.thumbnailPath = await MediaService.makeThumbnail(
      videoPath,
      (duration / 2).round(),
    );
    setState(() => project.clips.add(clip));
    await _save();
    _refreshWaveforms();
    _ensureThumbnails();
    _snack('Clip added.');
  }

  /// Add a video or image overlay (PIP) at the playhead. The media is
  /// copied into app storage like a clip, so the project survives
  /// gallery/cache cleanup. Default window: 3 s from the playhead (or
  /// to the end of the timeline when less is left).
  Future<void> _addOverlay(String kind) async {
    final picker = ImagePicker();
    final XFile? picked = kind == 'video'
        ? await picker.pickVideo(source: ImageSource.gallery)
        : await picker.pickImage(source: ImageSource.gallery);
    if (picked == null) return;
    var mediaPath = picked.path;
    try {
      mediaPath = await ProjectStore.copyMediaToAppStorage(picked.path);
    } catch (_) {
      // Fall back to the picked path if the copy fails.
    }
    if (kind == 'video') {
      final duration = await MediaService.getDurationMs(mediaPath) ?? 0;
      if (duration <= 0) {
        _snack('Could not read that video.');
        return;
      }
    } else if (!File(mediaPath).existsSync()) {
      _snack('Could not read that image.');
      return;
    }
    _pushUndo();
    final start = _playheadMs.round();
    final total = project.totalMs.round();
    final end = total > start
        ? math.min(start + 3000, total)
        : start + 3000;
    final item = OverlayItem(
      kind: kind,
      path: mediaPath,
      startMs: start,
      endMs: end,
    );
    setState(() {
      project.overlays.add(item);
      _selectedOverlay = project.overlays.length - 1;
    });
    await _save();
    if (kind == 'video') _ensureOverlayThumb(item);
    _snack(kind == 'video' ? 'Video overlay added.' : 'Image overlay added.');
  }

  /// Live overlay update from a timeline lane drag (move or edge
  /// resize). Undo is pushed once by onOverlayStart at drag start;
  /// the drag-end callback saves.
  Future<void> _onOverlayChange(int index, int startMs, int endMs) async {
    if (index < 0 || index >= project.overlays.length) return;
    final overlay = project.overlays[index];
    if (endMs - startMs < 300) return;
    setState(() {
      overlay.startMs = startMs;
      overlay.endMs = endMs;
    });
  }

  Future<void> _splitAtPlayhead() async {
    if (project.clips.isEmpty) return;
    final clip = project.clips[_selectedClip];
    final localOut = _playheadMs - _clipStartMs(_selectedClip);
    final sourceMs =
        (clip.trimStartMs + clip.sourceMsAtOutput(localOut)).round();
    if (sourceMs <= clip.trimStartMs + 300 ||
        sourceMs >= clip.trimEndMs - 300) {
      _snack('Move the playhead inside the clip to split it.');
      return;
    }
    _pushUndo();
    final second = VideoClip(
      path: clip.path,
      durationMs: clip.durationMs,
      trimStartMs: sourceMs,
      trimEndMs: clip.trimEndMs,
      speed: clip.speed,
      filterId: clip.filterId,
      thumbnailPath: clip.thumbnailPath,
    );
    second.volume = clip.volume;
    second.muted = clip.muted;
    second.fadeInMs = clip.fadeInMs;
    second.fadeOutMs = clip.fadeOutMs;
    second.reverse = clip.reverse;
    second.freezeMs = clip.freezeMs;
    second.chromaKey = clip.chromaKey;
    second.speedSegments = List<SpeedSegment>.of(clip.speedSegments);
    setState(() {
      clip.trimEndMs = sourceMs;
      project.clips.insert(_selectedClip + 1, second);
    });
    await _save();
    await _loadClip(_selectedClip, startMs: clip.trimStartMs);
    _refreshWaveforms();
    _snack('Clip split.');
  }

  Future<void> _removeSelectedClip() async {
    if (project.clips.isEmpty) return;
    _pushUndo();
    await _stopAllAudio();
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
      _refreshWaveforms();
    }
  }

  /// Live trim update from a timeline handle drag. The handle reports the
  /// new in/out points computed from the trim captured at drag start
  /// (see timeline_widget.dart), so applying them here is a plain
  /// assignment — no incremental delta math. Undo is pushed once by
  /// onTrimStart at drag start; the drag-end callback saves and re-seeks
  /// to the clip start.
  Future<void> _onTrimClip(int index, int trimStartMs, int trimEndMs) async {
    if (index < 0 || index >= project.clips.length) return;
    final clip = project.clips[index];
    if (trimEndMs - trimStartMs < 300) return;
    final startMoved = trimStartMs != clip.trimStartMs;
    setState(() {
      clip.trimStartMs = trimStartMs;
      clip.trimEndMs = trimEndMs;
      if (index == _selectedClip) {
        // Keep the preview inside the new range while dragging: follow
        // the start handle, and clamp the playhead if the end handle
        // moved in past it.
        final start = _clipStartMs(index);
        final end = start + clip.outputMs;
        if (startMoved || _playheadMs < start) {
          _playheadMs = start;
        } else if (_playheadMs > end) {
          _playheadMs = end;
        }
      }
    });
    if (index == _selectedClip && startMoved) {
      await _controller?.seekTo(Duration(milliseconds: trimStartMs));
    }
  }

  Future<void> _onReorderClip(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex) return;
    if (oldIndex < 0 ||
        oldIndex >= project.clips.length ||
        newIndex < 0 ||
        newIndex >= project.clips.length) {
      return;
    }
    _pushUndo();
    setState(() {
      final clip = project.clips.removeAt(oldIndex);
      project.clips.insert(newIndex, clip);
      _selectedClip = newIndex;
      _playheadMs = _clipStartMs(newIndex);
    });
    await _save();
    await _loadClip(newIndex);
    _refreshWaveforms();
  }

  // ---- music / voiceover / detached audio ---------------------------------

  Future<void> _pickMusic() async {
    final status = await Permission.audio.request();
    if (status.isPermanentlyDenied) {
      _snack('Audio permission is off — pick a song from the file picker.');
    }
    final result = await FilePicker.platform.pickFiles(type: FileType.audio);
    if (result == null || result.files.single.path == null) return;
    _pushUndo();
    setState(() {
      project.musicPath = result.files.single.path;
      project.musicName =
          result.files.single.name.replaceAll(RegExp(r'\.[^.]+$'), '');
      _musicSourcePath = null;
    });
    await _save();
    await _syncAudio(playing: _isPlaying);
    _snack('Music added.');
  }

  Future<void> _toggleVoiceoverRecord() async {
    if (_recording) {
      final path = await _recorder.stop();
      setState(() => _recording = false);
      if (path != null && path.isNotEmpty) {
        _pushUndo();
        setState(() {
          project.voiceoverPath = path;
          _voiceoverSourcePath = null;
        });
        await _save();
        _snack('Voiceover recorded.');
      }
      return;
    }
    final mic = await Permission.microphone.request();
    if (!mic.isGranted) {
      _snack('Microphone permission is needed to record a voiceover.');
      return;
    }
    if (!await _recorder.hasPermission()) {
      _snack('Microphone is not available.');
      return;
    }
    final docs = await getApplicationDocumentsDirectory();
    final out = p.join(
      docs.path,
      'voiceover_${DateTime.now().millisecondsSinceEpoch}.m4a',
    );
    try {
      await _recorder.start(const RecordConfig(), path: out);
      setState(() => _recording = true);
    } catch (_) {
      _snack('Could not start recording.');
    }
  }

  /// Detach the selected clip's audio onto its own audio track and mute
  /// the clip, so the audio can be moved/trimmed independently.
  Future<void> _detachAudio(VideoClip clip) async {
    final temp = await getTemporaryDirectory();
    final out = p.join(
      temp.path,
      'detached_${DateTime.now().millisecondsSinceEpoch}.m4a',
    );
    _snack('Extracting audio…');
    final ok = await MediaService.extractAudio(clip.path, out);
    if (!ok || !File(out).existsSync()) {
      _snack('Could not extract audio from this clip.');
      return;
    }
    _pushUndo();
    setState(() {
      project.audioTracks.add(AudioTrack(
        path: out,
        startMs: _clipStartMs(_selectedClip).round(),
        volume: 1.0,
        trimStartMs: clip.trimStartMs,
        trimEndMs: clip.trimEndMs,
      ));
      clip.muted = true;
    });
    await _controller?.setVolume(0);
    await _save();
    await _syncAudio(playing: _isPlaying);
    _snack('Audio detached — clip muted, audio is now its own track.');
  }

  // ---- export (P0-4, P0-5, P0-14) -------------------------------------------

  /// Progress line for the export sheet: percent + elapsed time + ETA
  /// once rendering has started, and a "still rendering" reassurance
  /// when no progress events have arrived for >10 s so a slow render on a
  /// low-end phone does not look frozen at 0%.
  static String _progressLabel({
    required double progress,
    required DateTime? startedAt,
    required DateTime? lastStatAt,
  }) {
    final pct = (progress * 100).round();
    if (startedAt == null) return 'Exporting… $pct%';
    final elapsed = DateTime.now().difference(startedAt).inSeconds;
    final elapsedStr =
        '${elapsed ~/ 60}:${(elapsed % 60).toString().padLeft(2, '0')}';
    if (progress > 0.02) {
      final etaSec =
          (elapsed / progress * (1 - progress)).round().clamp(0, 5999);
      final etaStr =
          '${etaSec ~/ 60}:${(etaSec % 60).toString().padLeft(2, '0')}';
      return 'Exporting… $pct%  •  $elapsedStr elapsed, ~$etaStr left';
    }
    if (lastStatAt != null &&
        DateTime.now().difference(lastStatAt).inSeconds > 10) {
      return 'Still rendering… $elapsedStr elapsed '
          '(large video, please wait)';
    }
    return 'Exporting… $pct%  •  $elapsedStr elapsed';
  }

  Future<void> _showExportSheet() async {
    if (project.clips.isEmpty) {
      _snack('Add a video clip first.');
      return;
    }
    var resolution = project.exportHeight;
    var fps = project.exportFps;
    var bitrateKbps = project.exportBitrateKbps;
    // 'quality' = the chosen bitrate (default); 'fast' = 60% of the
    // chosen bitrate (min 2000 kbps), passed as a bitrate override.
    var speed = 'quality';
    var progress = 0.0;
    var done = false;
    var failed = '';
    var failedDetails = '';
    var exportedPath = '';
    var savedCopyPath = '';
    var galleryFailed = false;
    var cancelling = false;
    var checking = false;
    DateTime? exportStartedAt;
    DateTime? lastStatAt;
    Timer? progressTimer;
    StateSetter? dialogSetState;

    /// One export run. [fastRetry] re-runs the same edits cheaper
    /// (720p) without changing the saved project.
    Future<void> runExport({required bool fastRetry}) async {
      if (!fastRetry) {
        project.exportHeight = resolution;
        project.exportFps = fps;
        project.exportBitrateKbps = bitrateKbps;
        await _save();
      }
      dialogSetState?.call(() {
        progress = 0;
        failed = '';
        failedDetails = '';
        galleryFailed = false;
        exportedPath = '';
        savedCopyPath = '';
        done = false;
        checking = !fastRetry;
      });
      if (mounted) setState(() => _exporting = true);

      // Preflight: fail fast with a plain message if the hardware
      // encoder cannot start on this phone at all. Skipped on a fast
      // retry — the first attempt already proved the encoder starts.
      if (!fastRetry) {
        try {
          await HardwareExporter.preflight();
        } on ExportException catch (e) {
          dialogSetState?.call(() {
            checking = false;
            failed = e.message;
            failedDetails = e.details;
          });
          if (mounted) setState(() => _exporting = false);
          return;
        } catch (e) {
          dialogSetState?.call(() {
            checking = false;
            failed = 'Export check failed: $e';
          });
          if (mounted) setState(() => _exporting = false);
          return;
        }
        dialogSetState?.call(() => checking = false);
      }

      await ExportForeground.start(title: 'Exporting ${project.name}');
      await WakelockPlus.enable();
      exportStartedAt = DateTime.now();
      lastStatAt = DateTime.now();
      progressTimer?.cancel();
      progressTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => dialogSetState?.call(() {}),
      );
      try {
        // 'fast' speed renders at a lower bitrate (60% of the chosen
        // bitrate, min 2000 kbps); 'quality' uses the chosen bitrate.
        // When no bitrate is chosen (Auto = engine default) there is
        // nothing to lower, so no override is passed. A fast retry
        // only drops the height to 720p.
        final bitrateOverride = speed == 'fast' && bitrateKbps > 0
            ? math.max(2000, (bitrateKbps * 0.6).round())
            : null;
        final file = await HardwareExporter.export(
          project,
          bitrateKbpsOverride: bitrateOverride,
          heightOverride: fastRetry ? 720 : null,
          onProgress: (p) {
            progress = p;
            lastStatAt = DateTime.now();
            dialogSetState?.call(() {});
            ExportForeground.updateProgress(p);
          },
          onWarning: (w) {
            if (mounted) _snack(w);
          },
        );
        exportedPath = file.path;
        // Keep a copy in the app documents folder so the file survives
        // temp-dir cleanup even if the Gallery save fails.
        try {
          final docs = await getApplicationDocumentsDirectory();
          final dir = Directory(p.join(docs.path, 'Edivison exports'));
          await dir.create(recursive: true);
          final copyPath = p.join(
            dir.path,
            'edivison_export_${DateTime.now().millisecondsSinceEpoch}.mp4',
          );
          savedCopyPath = (await file.copy(copyPath)).path;
        } catch (_) {
          savedCopyPath = '';
        }
        // P0-4: only claim success when the Gallery save actually
        // succeeds.
        try {
          await Gal.putVideo(file.path);
          dialogSetState?.call(() {
            done = true;
          });
        } catch (_) {
          dialogSetState?.call(() {
            galleryFailed = true;
          });
        }
      } on ExportException catch (e) {
        dialogSetState?.call(() {
          failed = e.message;
          failedDetails = e.details;
        });
      } catch (e) {
        dialogSetState?.call(() {
          failed = 'Export failed: $e';
        });
      } finally {
        progressTimer?.cancel();
        await ExportForeground.stop();
        await WakelockPlus.disable();
        if (mounted) setState(() => _exporting = false);
      }
    }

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
            final busy = _exporting || HardwareExporter.isExporting;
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
                    'The video is rendered on your phone with the hardware video engine. '
                    '1080p takes longer on big videos — keep the app open.',
                    style: TextStyle(
                      color: EdivisonTheme.textMuted,
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(height: 14),
                  const Text('Resolution', style: TextStyle(fontSize: 13)),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      for (final res in <int>[720, 1080, 2160])
                        Padding(
                          padding: const EdgeInsets.only(right: 10),
                          child: OptionChip(
                            label: res == 2160 ? '4K' : '${res}p',
                            selected: resolution == res,
                            onTap: () => setState(() => resolution = res),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text('Frame rate', style: TextStyle(fontSize: 13)),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      for (final f in <int>[24, 30, 60])
                        Padding(
                          padding: const EdgeInsets.only(right: 10),
                          child: OptionChip(
                            label: '$f fps',
                            selected: fps == f,
                            onTap: () => setState(() => fps = f),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text('Bitrate', style: TextStyle(fontSize: 13)),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      for (final (label, kbps) in <(String, int)>[
                        ('Auto', 0),
                        ('Low', 4000),
                        ('Medium', 8000),
                        ('High', 16000),
                      ])
                        Padding(
                          padding: const EdgeInsets.only(right: 10),
                          child: OptionChip(
                            label: label,
                            selected: bitrateKbps == kbps,
                            onTap: () =>
                                setState(() => bitrateKbps = kbps),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text('Speed', style: TextStyle(fontSize: 13)),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: OptionChip(
                          label: 'Quality',
                          selected: speed == 'quality',
                          onTap: () => setState(() => speed = 'quality'),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: OptionChip(
                          label: 'Fast',
                          selected: speed == 'fast',
                          onTap: () => setState(() => speed = 'fast'),
                        ),
                      ),
                      const Expanded(
                        child: Text(
                          'Fast renders quicker on this phone, '
                          'with slightly lower quality.',
                          style: TextStyle(
                            color: EdivisonTheme.textMuted,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  if (busy) ...[
                    LinearProgressIndicator(
                      value: done ? 1 : (progress == 0 ? null : progress),
                      backgroundColor: EdivisonTheme.track,
                      color: EdivisonTheme.accent,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      done
                          ? 'Saved to Gallery ✓'
                          : cancelling
                              ? 'Cancelling…'
                              : checking
                                  ? 'Checking…'
                                  : _progressLabel(
                                      progress: progress,
                                      startedAt: exportStartedAt,
                                      lastStatAt: lastStatAt,
                                    ),
                      style: const TextStyle(fontSize: 13),
                    ),
                  ],
                  if (galleryFailed && exportedPath.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    const Text(
                      'Exported, but the Gallery save failed. The file is '
                      'still on your phone:',
                      style: TextStyle(fontSize: 13),
                    ),
                    const SizedBox(height: 4),
                    SelectableText(
                      exportedPath,
                      style: const TextStyle(
                        fontSize: 12,
                        color: EdivisonTheme.textMuted,
                      ),
                    ),
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      onPressed: () async {
                        try {
                          await Gal.putVideo(exportedPath);
                          dialogSetState?.call(() {
                            galleryFailed = false;
                            done = true;
                          });
                        } catch (_) {
                          if (mounted) {
                            _snack('Gallery save failed again.');
                          }
                        }
                      },
                      icon: const Icon(Icons.refresh, size: 18),
                      label: const Text('Retry Gallery save'),
                    ),
                  ],
                  if (exportedPath.isNotEmpty) ...[
                    if (savedCopyPath.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      const Text(
                        'A copy is also saved on your phone at:',
                        style: TextStyle(fontSize: 13),
                      ),
                      const SizedBox(height: 4),
                      SelectableText(
                        savedCopyPath,
                        style: const TextStyle(
                          fontSize: 12,
                          color: EdivisonTheme.textMuted,
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      onPressed: () async {
                        try {
                          await SharePlus.instance.share(
                            ShareParams(
                              files: [XFile(exportedPath)],
                              text: 'Video exported with Edivison',
                            ),
                          );
                        } catch (e) {
                          if (mounted) _snack('Share failed: $e');
                        }
                      },
                      icon: const Icon(Icons.share, size: 18),
                      label: const Text('Share video'),
                    ),
                  ],
                  if (failed.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      failed,
                      style: const TextStyle(
                        color: Colors.red,
                        fontSize: 13,
                      ),
                    ),
                    if (failedDetails.isNotEmpty)
                      ExpansionTile(
                        title: const Text(
                          'Details',
                          style: TextStyle(fontSize: 13),
                        ),
                        children: [
                          Container(
                            height: 160,
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: EdivisonTheme.track,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: SingleChildScrollView(
                              child: SelectableText(
                                failedDetails,
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontFamily: 'monospace',
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      onPressed: busy
                          ? null
                          : () => runExport(fastRetry: true),
                      icon: const Icon(Icons.bolt, size: 18),
                      label: const Text(
                        'Retry faster (720p)',
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: ElevatedButton.icon(
                          onPressed: busy
                              ? null
                              : () => runExport(fastRetry: false),
                          icon: const Icon(Icons.ios_share),
                          label: Text(busy ? 'Exporting…' : 'Export'),
                        ),
                      ),
                      if (busy) ...[
                        const SizedBox(width: 10),
                        OutlinedButton.icon(
                          onPressed: cancelling
                              ? null
                              : () {
                                  HardwareExporter.cancelExport();
                                  dialogSetState?.call(() {
                                    cancelling = true;
                                  });
                                },
                          icon: const Icon(Icons.cancel_outlined, size: 18),
                          label: const Text('Cancel'),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            );
          },
        );
      },
    );
    // The 1 s progress timer only refreshes the sheet; stop it when the
    // sheet closes (the export task's finally also cancels it).
    progressTimer?.cancel();
    // NOTE: intentionally no `_exporting = false` here — closing the sheet
    // must not clear the in-flight guard (P0-5); only the export task's
    // finally block clears it.
  }

  // ---- UI ------------------------------------------------------------------

  String _fmt(double ms) {
    final total = (ms / 1000).round();
    final m = total ~/ 60;
    final s = total % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  double _previewAspect() {
    switch (project.canvas) {
      case '9:16':
        return 9 / 16;
      case '16:9':
        return 16 / 9;
      case '1:1':
        return 1;
      case '4:3':
        return 4 / 3;
      default:
        return _controller?.value.aspectRatio ?? 16 / 9;
    }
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
            icon: const Icon(Icons.undo),
            tooltip: 'Undo',
            onPressed: _undoStack.canUndo ? _doUndo : null,
          ),
          IconButton(
            icon: const Icon(Icons.redo),
            tooltip: 'Redo',
            onPressed: _undoStack.canRedo ? _doRedo : null,
          ),
          IconButton(
            icon: const Icon(Icons.ios_share),
            tooltip: 'Export',
            onPressed: _showExportSheet,
          ),
        ],
      ),
      body: project.clips.isEmpty
          ? _emptyState()
          : LayoutBuilder(
              builder: (context, constraints) {
                // Fixed chrome below the preview that must always fit:
                // gap 10 + timeline header 48 + TimelineWidget (192 dp
                // without overlays, 246 dp with the overlay lane) +
                // gap 6 + toolbar ~58 + bottom gap 8, plus a guaranteed
                // 150 dp for the tool panel when one is open. The
                // preview is capped at whatever height is left, so on a
                // short screen with a tall (9:16) video the preview
                // shrinks instead of crushing the tool panel / toolbar.
                final timelineH =
                    project.overlays.isEmpty ? 192.0 : 246.0;
                final fixedChrome =
                    10.0 + 48.0 + timelineH + 6.0 + 58.0 + 8.0;
                const toolPanelMin = 150.0;
                final reserve = fixedChrome +
                    (_activeTool == EditorTool.none ? 0 : toolPanelMin);
                final maxPreview =
                    (constraints.maxHeight - reserve).clamp(140.0, 420.0);
                return Column(
                  children: [
                    _previewArea(filter, maxPreview),
                    const SizedBox(height: 10),
                    _timelineHeader(),
                    TimelineWidget(
                      project: project,
                      selectedClip: _selectedClip,
                      onSelectClip: (i) async {
                        await _loadClip(i);
                        if (mounted) {
                          setState(() {
                            _playheadMs = _clipStartMs(i);
                          });
                        }
                      },
                      onAddClip: _addClip,
                      onSeek: _seekToGlobal,
                      playheadMs: _playheadMs,
                      waveformPaths: _waveformPaths,
                      filmstrips: _filmstrips,
                      onTrimClip: _onTrimClip,
                      onTrimStart: _pushUndo,
                      onTrimEnd: () async {
                        await _save();
                        await _seekToGlobal(
                          _clipStartMs(_selectedClip),
                        );
                      },
                      onReorderClip: _onReorderClip,
                      selectedOverlay: _selectedOverlay,
                      onSelectOverlay: (i) => setState(() {
                        _selectedOverlay = i;
                        _selectedText = null;
                        _selectedSticker = null;
                        _activeTool = EditorTool.overlay;
                      }),
                      onOverlayChange: _onOverlayChange,
                      onOverlayStart: _pushUndo,
                      onOverlayEnd: () => _save(),
                      zoom: _zoom,
                    ),
                    const SizedBox(height: 6),
                    if (_activeTool != EditorTool.none)
                      Expanded(child: _toolPanel(clip)),
                    _toolbar(),
                    const SizedBox(height: 8),
                  ],
                );
              },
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

  Widget _previewArea(FilterPreset filter, double maxHeight) {
    final controller = _controller;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final aspect = _previewAspect();
          var previewWidth = constraints.maxWidth;
          var previewHeight = previewWidth / aspect;
          if (previewHeight > maxHeight) {
            previewHeight = maxHeight;
            previewWidth = previewHeight * aspect;
          }
          final scale = previewHeight / 1080.0;
          return Center(
            child: SizedBox(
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
                      else if (_clipLoadFailed)
                        _clipErrorState()
                      else
                        const Center(
                          child: CircularProgressIndicator(
                            color: EdivisonTheme.accent,
                          ),
                        ),
                      if (_overlaysVisible) ...[
                        ..._textOverlays(previewWidth, previewHeight, scale),
                        ..._stickerOverlays(previewWidth, previewHeight, scale),
                        ..._overlayOverlays(previewWidth, previewHeight),
                      ],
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
                                  final clip =
                                      project.clips[_selectedClip];
                                  await _controller?.setVolume(
                                    _muted
                                        ? 0
                                        : (clip.muted ? 0 : clip.volume),
                                  );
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
                                        trimEndMs: clip.trimEndMs,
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
            ),
          );
        },
      ),
    );
  }

  Widget _clipErrorState() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.broken_image_outlined,
              color: Colors.white70, size: 40),
          const SizedBox(height: 8),
          const Text(
            'Could not open this video.',
            style: TextStyle(color: Colors.white),
          ),
          const SizedBox(height: 10),
          ElevatedButton(
            onPressed: () => _loadClip(_selectedClip),
            child: const Text('Retry'),
          ),
        ],
      ),
    );
  }

  // ---- keyframes -------------------------------------------------------------

  /// Interpolated [x, y, scale, opacity] for an overlay at the playhead,
  /// from its keyframes. Falls back to the overlay's base values when there
  /// are no keyframes (or a keyframe leaves a field null).
  /// Keyframe times are offsets from the overlay's [startMs] (same basis
  /// the export uses), so the playhead is converted to local time first.
  List<double> _interpKeyframes(
    List<Keyframe> keyframes,
    double baseX,
    double baseY,
    double baseScale,
    int startMs,
  ) {
    if (keyframes.isEmpty) return <double>[baseX, baseY, baseScale, 1.0];
    final localMs = _playheadMs - startMs;
    final sorted = List<Keyframe>.of(keyframes)
      ..sort((a, b) => a.timeMs.compareTo(b.timeMs));
    Keyframe? before;
    Keyframe? after;
    for (final kf in sorted) {
      if (kf.timeMs <= localMs) {
        before = kf;
      } else {
        after = kf;
        break;
      }
    }
    if (before == null) {
      final f = sorted.first;
      return <double>[
        f.x ?? baseX,
        f.y ?? baseY,
        f.scale ?? baseScale,
        f.opacity ?? 1.0,
      ];
    }
    if (after == null) {
      return <double>[
        before.x ?? baseX,
        before.y ?? baseY,
        before.scale ?? baseScale,
        before.opacity ?? 1.0,
      ];
    }
    final t = ((localMs - before.timeMs) / (after.timeMs - before.timeMs))
        .clamp(0.0, 1.0);
    double lerp(double? a, double? b, double base) {
      final start = a ?? base;
      final end = b ?? a ?? base;
      return start + (end - start) * t;
    }

    return <double>[
      lerp(before.x, after.x, baseX),
      lerp(before.y, after.y, baseY),
      lerp(before.scale, after.scale, baseScale),
      lerp(before.opacity, after.opacity, 1.0),
    ];
  }

  void _addKeyframeForText(TextOverlay item) {
    _pushUndo();
    setState(() {
      item.keyframes.add(Keyframe(
        timeMs: math.max(0, (_playheadMs - item.startMs).round()),
        x: item.x,
        y: item.y,
        scale: item.fontSize / 48,
        opacity: 1.0,
      ));
      _activeKfText = item.keyframes.length - 1;
    });
    _save();
  }

  void _addKeyframeForSticker(StickerItem item) {
    _pushUndo();
    setState(() {
      item.keyframes.add(Keyframe(
        timeMs: math.max(0, (_playheadMs - item.startMs).round()),
        x: item.x,
        y: item.y,
        scale: item.size / 120,
        opacity: 1.0,
      ));
      _activeKfSticker = item.keyframes.length - 1;
    });
    _save();
  }

  Widget _keyframeSection({
    required List<Keyframe> keyframes,
    required int? active,
    required ValueChanged<int?> onActive,
    required VoidCallback onAdd,
    required VoidCallback onDelete,
    int startMs = 0,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'Keyframes',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const Spacer(),
            OutlinedButton.icon(
              onPressed: onAdd,
              icon: const Icon(Icons.add, size: 16),
              label: const Text('Add keyframe'),
            ),
          ],
        ),
        const Text(
          'Adds a keyframe at the playhead with the current position. '
          'Drag the overlay while a keyframe is selected to move it.',
          style: TextStyle(color: EdivisonTheme.textMuted, fontSize: 12),
        ),
        if (keyframes.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              'No keyframes yet.',
              style: TextStyle(color: EdivisonTheme.textMuted, fontSize: 12),
            ),
          )
        else ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (var i = 0; i < keyframes.length; i++)
                OptionChip(
                  label: _fmt((startMs + keyframes[i].timeMs).toDouble()),
                  selected: active == i,
                  onTap: () => onActive(active == i ? null : i),
                ),
            ],
          ),
          if (active != null && active < keyframes.length)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: OutlinedButton.icon(
                onPressed: onDelete,
                icon: const Icon(Icons.delete_outline, size: 16),
                label: const Text('Delete selected keyframe'),
              ),
            ),
        ],
      ],
    );
  }

  // ---- overlays (P0-6: centre anchor) ---------------------------------------

  List<Widget> _textOverlays(
      double width, double height, double scale) {
    final widgets = <Widget>[];
    for (var i = 0; i < project.texts.length; i++) {
      final item = project.texts[i];
      final visible = _playheadMs >= item.startMs &&
          (item.endMs <= 0 || _playheadMs <= item.endMs);
      if (!visible) continue;
      final selected = _selectedText == i;
      final eff = _interpKeyframes(
        item.keyframes,
        item.x,
        item.y,
        item.fontSize / 48,
        item.startMs,
      );
      final elapsed = _playheadMs - item.startMs;
      var opacity = eff[3];
      var dx = 0.0;
      var dy = 0.0;
      var animScale = 1.0;
      var shownText = item.text;
      switch (item.animation) {
        case 'fade':
          opacity *= (elapsed / 300).clamp(0.0, 1.0);
          break;
        case 'slideUp':
          dy = (1 - (elapsed / 300).clamp(0.0, 1.0)) * 24;
          opacity *= (elapsed / 300).clamp(0.0, 1.0);
          break;
        case 'slideLeft':
          dx = (1 - (elapsed / 300).clamp(0.0, 1.0)) * 40;
          opacity *= (elapsed / 300).clamp(0.0, 1.0);
          break;
        case 'pop':
          animScale = elapsed < 200 ? 0.6 + 0.4 * (elapsed / 200) : 1.0;
          break;
        case 'typewriter':
          final chars =
              (item.text.length * (elapsed / 900)).clamp(0, item.text.length);
          shownText = item.text.substring(0, chars.round());
          break;
        default:
          break;
      }
      final fontSize = math.max(12.0, item.fontSize * eff[2] * scale * animScale);
      widgets.add(
        // Centre anchor: x/y are the CENTRE of the overlay as a fraction
        // of the frame (same anchor the export uses).
        Positioned(
          left: eff[0] * width,
          top: eff[1] * height,
          child: FractionalTranslation(
            translation: const Offset(-0.5, -0.5),
            child: Transform.translate(
              offset: Offset(dx, dy),
              child: Opacity(
                opacity: opacity.clamp(0.0, 1.0),
                child: GestureDetector(
                  onTap: () => setState(() {
                    _selectedText = i;
                    _selectedSticker = null;
                    _selectedOverlay = null;
                    _activeKfText = null;
                    _activeTool = EditorTool.text;
                  }),
                  onPanUpdate: (d) {
                    setState(() {
                      final kfIndex = _activeKfText;
                      if (kfIndex != null &&
                          kfIndex < item.keyframes.length) {
                        final kf = item.keyframes[kfIndex];
                        item.keyframes[kfIndex] = Keyframe(
                          timeMs: kf.timeMs,
                          x: ((kf.x ?? item.x) + d.delta.dx / width)
                              .clamp(0.0, 1.0),
                          y: ((kf.y ?? item.y) + d.delta.dy / height)
                              .clamp(0.0, 1.0),
                          scale: kf.scale,
                          opacity: kf.opacity,
                        );
                      } else {
                        item.x = (item.x + d.delta.dx / width)
                            .clamp(0.0, 1.0);
                        item.y = (item.y + d.delta.dy / height)
                            .clamp(0.0, 1.0);
                      }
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
                          ? Border.all(
                              color: EdivisonTheme.accent, width: 1.5)
                          : null,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      shownText,
                      style: TextStyle(
                        color: Color(item.color),
                        fontFamily: item.fontFamily,
                        fontSize: fontSize,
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
      final eff = _interpKeyframes(
        item.keyframes,
        item.x,
        item.y,
        item.size / 120,
        item.startMs,
      );
      widgets.add(
        Positioned(
          left: eff[0] * width,
          top: eff[1] * height,
          child: FractionalTranslation(
            translation: const Offset(-0.5, -0.5),
            child: Opacity(
              opacity: eff[3].clamp(0.0, 1.0),
              child: GestureDetector(
                onTap: () => setState(() {
                  _selectedSticker = i;
                  _selectedText = null;
                  _selectedOverlay = null;
                  _activeKfSticker = null;
                  _activeTool = EditorTool.sticker;
                }),
                onPanUpdate: (d) {
                  setState(() {
                    final kfIndex = _activeKfSticker;
                    if (kfIndex != null &&
                        kfIndex < item.keyframes.length) {
                      final kf = item.keyframes[kfIndex];
                      item.keyframes[kfIndex] = Keyframe(
                        timeMs: kf.timeMs,
                        x: ((kf.x ?? item.x) + d.delta.dx / width)
                            .clamp(0.0, 1.0),
                        y: ((kf.y ?? item.y) + d.delta.dy / height)
                            .clamp(0.0, 1.0),
                        scale: kf.scale,
                        opacity: kf.opacity,
                      );
                    } else {
                      item.x = (item.x + d.delta.dx / width)
                          .clamp(0.0, 1.0);
                      item.y = (item.y + d.delta.dy / height)
                          .clamp(0.0, 1.0);
                    }
                  });
                },
                onPanEnd: (_) => _save(),
                child: Container(
                  decoration: BoxDecoration(
                    border: selected
                        ? Border.all(
                            color: EdivisonTheme.accent, width: 1.5)
                        : null,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    item.emoji,
                    style: TextStyle(fontSize: item.size * eff[2] * scale),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    return widgets;
  }

  /// Video / image overlays (PIP) on the preview. Centre-anchored at
  /// x/y with width = widthFrac x preview width, keeping the media's
  /// own aspect — the same anchor the export uses.
  ///
  /// Video overlays are shown as their FIRST FRAME here, not as a
  /// second live video player: keeping a second VideoPlayerController
  /// in sync with the main controller across clip switches, seeks and
  /// reverse previews proved too fragile for a reliable preview, and a
  /// still is enough to place/size the overlay. The EXPORT still
  /// composites the full moving video (with its audio).
  List<Widget> _overlayOverlays(double width, double height) {
    final widgets = <Widget>[];
    for (var i = 0; i < project.overlays.length; i++) {
      final item = project.overlays[i];
      final visible = _playheadMs >= item.startMs &&
          (item.endMs <= 0 || _playheadMs <= item.endMs);
      if (!visible) continue;
      final selected = _selectedOverlay == i;
      final w = item.widthFrac * width;
      Widget media;
      if (item.isVideo) {
        final thumb = _overlayThumbs[item.path];
        if (thumb != null && File(thumb).existsSync()) {
          media = Image.file(
            File(thumb),
            width: w,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => _overlayPlaceholder(w),
          );
        } else {
          _ensureOverlayThumb(item);
          media = _overlayPlaceholder(w);
        }
      } else {
        media = Image.file(
          File(item.path),
          width: w,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => _overlayPlaceholder(w),
        );
      }
      widgets.add(
        Positioned(
          left: item.x * width,
          top: item.y * height,
          child: FractionalTranslation(
            translation: const Offset(-0.5, -0.5),
            child: GestureDetector(
              onTap: () => setState(() {
                _selectedOverlay = i;
                _selectedText = null;
                _selectedSticker = null;
                _activeTool = EditorTool.overlay;
              }),
              onPanStart: (_) => _pushUndo(),
              onPanUpdate: (d) {
                setState(() {
                  item.x =
                      (item.x + d.delta.dx / width).clamp(0.0, 1.0);
                  item.y =
                      (item.y + d.delta.dy / height).clamp(0.0, 1.0);
                });
              },
              onPanEnd: (_) => _save(),
              child: Container(
                decoration: BoxDecoration(
                  border: selected
                      ? Border.all(
                          color: EdivisonTheme.accent, width: 1.5)
                      : null,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: media,
              ),
            ),
          ),
        ),
      );
    }
    return widgets;
  }

  Widget _overlayPlaceholder(double width) => Container(
        width: width,
        height: width * 9 / 16,
        color: Colors.black54,
        alignment: Alignment.center,
        child: const Icon(
          Icons.video_collection_outlined,
          color: Colors.white70,
          size: 28,
        ),
      );

  /// First-frame thumbnail for a video overlay, for the preview still.
  Future<void> _ensureOverlayThumb(OverlayItem item) async {
    if (_overlayThumbs.containsKey(item.path) ||
        _overlayThumbPending.contains(item.path)) {
      return;
    }
    _overlayThumbPending.add(item.path);
    final thumb = await MediaService.makeThumbnail(item.path, 0);
    _overlayThumbPending.remove(item.path);
    if (thumb != null && mounted) {
      setState(() => _overlayThumbs[item.path] = thumb);
    }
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
      (EditorTool.overlay, Icons.layers_outlined, 'Overlay'),
      (EditorTool.fx, Icons.blur_on, 'FX'),
      (EditorTool.canvas, Icons.crop_original, 'Canvas'),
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
            const SizedBox(height: 14),
            const PanelTitle('Clip audio'),
            PanelSlider(
              label: 'Volume',
              value: clip.volume,
              min: 0,
              max: 1,
              onChanged: (v) => setState(() {
                clip.volume = v;
                _controller?.setVolume(
                  _muted ? 0 : (clip.muted ? 0 : v),
                );
              }),
              onChangeEnd: (_) => _save(),
            ),
            SwitchListTile(
              title: const Text('Mute clip', style: TextStyle(fontSize: 13)),
              value: clip.muted,
              contentPadding: EdgeInsets.zero,
              onChanged: (v) async {
                _pushUndo();
                setState(() => clip.muted = v);
                await _controller?.setVolume(
                  _muted ? 0 : (v ? 0 : clip.volume),
                );
                await _save();
              },
            ),
            PanelSlider(
              label: 'Fade in',
              value: clip.fadeInMs.toDouble(),
              min: 0,
              max: 2000,
              valueLabel: '${(clip.fadeInMs / 1000).toStringAsFixed(1)}s',
              onChanged: (v) =>
                  setState(() => clip.fadeInMs = v.round()),
              onChangeEnd: (_) => _save(),
            ),
            PanelSlider(
              label: 'Fade out',
              value: clip.fadeOutMs.toDouble(),
              min: 0,
              max: 2000,
              valueLabel: '${(clip.fadeOutMs / 1000).toStringAsFixed(1)}s',
              onChanged: (v) =>
                  setState(() => clip.fadeOutMs = v.round()),
              onChangeEnd: (_) => _save(),
            ),
            SwitchListTile(
              title: const Text('Reverse', style: TextStyle(fontSize: 13)),
              subtitle: const Text(
                'Preview plays backwards; export reverses video + audio.',
                style: TextStyle(fontSize: 12),
              ),
              value: clip.reverse,
              contentPadding: EdgeInsets.zero,
              onChanged: (v) async {
                _pushUndo();
                setState(() => clip.reverse = v);
                await _save();
                if (v) {
                  if (_isPlaying) {
                    // Switch the running preview to backwards playback.
                    await _startReversePreview();
                  } else {
                    // Park the preview on the clip end: that is the
                    // first frame of the reversed clip.
                    await _controller
                        ?.seekTo(Duration(milliseconds: clip.trimEndMs));
                    if (mounted) {
                      setState(() => _playheadMs =
                          _clipStartMs(_selectedClip) + clip.outputMs);
                    }
                  }
                } else if (_reversePreviewActive) {
                  _stopReversePreview();
                  if (mounted) setState(() => _isPlaying = false);
                }
              },
            ),
            Row(
              children: [
                const Text('Freeze frame', style: TextStyle(fontSize: 13)),
                const SizedBox(width: 8),
                for (final (label, ms) in <(String, int)>[
                  ('Off', 0),
                  ('0.5s', 500),
                  ('1s', 1000),
                  ('2s', 2000),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: OptionChip(
                      label: label,
                      selected: clip.freezeMs == ms,
                      onTap: () async {
                        _pushUndo();
                        setState(() => clip.freezeMs = ms);
                        await _save();
                      },
                    ),
                  ),
              ],
            ),
            SwitchListTile(
              title: const Text('Chroma key (green screen)',
                  style: TextStyle(fontSize: 13)),
              subtitle: const Text(
                'Removes the green background at export.',
                style: TextStyle(
                  color: EdivisonTheme.textMuted,
                  fontSize: 12,
                ),
              ),
              value: clip.chromaKey,
              contentPadding: EdgeInsets.zero,
              onChanged: (v) async {
                _pushUndo();
                setState(() => clip.chromaKey = v);
                await _save();
              },
            ),
            const SizedBox(height: 6),
            OutlinedButton.icon(
              onPressed: () => _detachAudio(clip),
              icon: const Icon(Icons.audio_file_outlined, size: 18),
              label: const Text('Detach audio'),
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
                      _pushUndo();
                      setState(() => clip.filterId = preset.id);
                      await _save();
                    },
                  ),
              ],
            ),
            const SizedBox(height: 12),
            PanelSlider(
              label: 'Intensity',
              value: project.filterIntensity,
              min: 0,
              max: 1,
              valueLabel:
                  '${(project.filterIntensity * 100).round()}%',
              onChanged: (v) =>
                  setState(() => project.filterIntensity = v),
              onChangeEnd: (_) => _save(),
            ),
            PanelSlider(
              label: 'Brightness',
              value: project.brightness,
              min: -1,
              max: 1,
              onChanged: (v) => setState(() => project.brightness = v),
              onChangeEnd: (_) => _save(),
            ),
            PanelSlider(
              label: 'Contrast',
              value: project.contrast,
              min: 0,
              max: 2,
              onChanged: (v) => setState(() => project.contrast = v),
              onChangeEnd: (_) => _save(),
            ),
            PanelSlider(
              label: 'Saturation',
              value: project.saturation,
              min: 0,
              max: 2,
              onChanged: (v) => setState(() => project.saturation = v),
              onChangeEnd: (_) => _save(),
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
        return _musicPanel();

      case EditorTool.speed:
        return _speedPanel(clip);

      case EditorTool.sticker:
        return _stickerPanel();

      case EditorTool.overlay:
        return _overlayPanel();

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
              runSpacing: 8,
              children: [
                for (final (type, label) in <(TransitionType, String)>[
                  (TransitionType.none, 'None'),
                  (TransitionType.fade, 'Fade'),
                  (TransitionType.wipeLeft, 'Wipe left'),
                  (TransitionType.slideLeft, 'Slide left'),
                  (TransitionType.dissolve, 'Dissolve'),
                  (TransitionType.circleOpen, 'Circle open'),
                ])
                  OptionChip(
                    label: label,
                    selected: project.transition == type,
                    onTap: () async {
                      _pushUndo();
                      setState(() => project.transition = type);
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
                for (final res in <int>[720, 1080, 2160])
                  OptionChip(
                    label: res == 2160 ? '4K' : '${res}p',
                    selected: project.exportHeight == res,
                    onTap: () async {
                      _pushUndo();
                      setState(() => project.exportHeight = res);
                      await _save();
                    },
                  ),
              ],
            ),
            const SizedBox(height: 12),
            const Text('Frame rate', style: TextStyle(fontSize: 13)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final f in <int>[24, 30, 60])
                  OptionChip(
                    label: '$f fps',
                    selected: project.exportFps == f,
                    onTap: () async {
                      _pushUndo();
                      setState(() => project.exportFps = f);
                      await _save();
                    },
                  ),
              ],
            ),
            const SizedBox(height: 12),
            const Text('Bitrate', style: TextStyle(fontSize: 13)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final (label, kbps) in <(String, int)>[
                  ('Auto', 0),
                  ('Low', 4000),
                  ('Medium', 8000),
                  ('High', 16000),
                ])
                  OptionChip(
                    label: label,
                    selected: project.exportBitrateKbps == kbps,
                    onTap: () async {
                      _pushUndo();
                      setState(() => project.exportBitrateKbps = kbps);
                      await _save();
                    },
                  ),
              ],
            ),
          ],
        );

      case EditorTool.canvas:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const PanelTitle('Canvas'),
            const Text('Aspect ratio', style: TextStyle(fontSize: 13)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final (value, label) in <(String, String)>[
                  ('source', 'Original'),
                  ('9:16', '9:16'),
                  ('16:9', '16:9'),
                  ('1:1', '1:1'),
                  ('4:3', '4:3'),
                ])
                  OptionChip(
                    label: label,
                    selected: project.canvas == value,
                    onTap: () async {
                      _pushUndo();
                      setState(() => project.canvas = value);
                      await _save();
                    },
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                OutlinedButton.icon(
                  onPressed: () async {
                    _pushUndo();
                    setState(() {
                      project.rotation = (project.rotation + 90) % 360;
                    });
                    await _save();
                  },
                  icon: const Icon(Icons.rotate_right, size: 18),
                  label: Text('Rotate ${project.rotation}°'),
                ),
                const SizedBox(width: 10),
                OptionChip(
                  label: 'Flip H',
                  selected: project.flipH,
                  onTap: () async {
                    _pushUndo();
                    setState(() => project.flipH = !project.flipH);
                    await _save();
                  },
                ),
                const SizedBox(width: 8),
                OptionChip(
                  label: 'Flip V',
                  selected: project.flipV,
                  onTap: () async {
                    _pushUndo();
                    setState(() => project.flipV = !project.flipV);
                    await _save();
                  },
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'Rotation and flips are applied at export; the preview '
              'keeps the source orientation.',
              style: TextStyle(
                color: EdivisonTheme.textMuted,
                fontSize: 12,
              ),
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
    final selected =
        _selectedText != null && _selectedText! < project.texts.length
            ? project.texts[_selectedText!]
            : null;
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
                _pushUndo();
                final start = _playheadMs.round();
                setState(() {
                  project.texts.add(TextOverlay(
                    text: text,
                    startMs: start,
                    endMs: (start + 3000)
                        .clamp(0, project.totalMs.round()),
                  ));
                  _selectedText = project.texts.length - 1;
                  _activeKfText = null;
                });
                await _save();
                controller.clear();
              },
              child: const Text('Add'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        const Text('Templates', style: TextStyle(fontSize: 13)),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          children: [
            for (final (label, size, color, anim, y) in
                <(String, double, int, String, double)>[
                  ('Title', 72, 0xFFFFFFFF, 'pop', 0.5),
                  ('Subtitle', 36, 0xFFFFFFFF, 'fade', 0.85),
                  ('Lower third', 40, 0xFFFFFF00, 'slideUp', 0.85),
                ])
              OptionChip(
                label: label,
                selected: false,
                onTap: () {
                  if (selected == null) {
                    _snack('Add some text first, then pick a template.');
                    return;
                  }
                  _pushUndo();
                  setState(() {
                    selected.fontSize = size;
                    selected.color = color;
                    selected.animation = anim;
                    selected.y = y;
                  });
                  _save();
                },
              ),
          ],
        ),
        if (selected != null) ...[
          const SizedBox(height: 12),
          Text(
            'Selected: "${selected.text}"',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          const Text('Drag it on the preview to move it.',
              style: TextStyle(
                color: EdivisonTheme.textMuted,
                fontSize: 12,
              )),
          const SizedBox(height: 8),
          const Text('Colour', style: TextStyle(fontSize: 13)),
          const SizedBox(height: 6),
          ColorSwatchRow(
            colors: _textColors,
            selectedValue: selected.color,
            onSelect: (value) async {
              _pushUndo();
              setState(() => selected.color = value);
              await _save();
            },
          ),
          const SizedBox(height: 10),
          const Text('Font', style: TextStyle(fontSize: 13)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            children: [
              for (final font in _textFonts)
                OptionChip(
                  label: font,
                  selected: selected.fontFamily == font,
                  onTap: () async {
                    _pushUndo();
                    setState(() => selected.fontFamily = font);
                    await _save();
                  },
                ),
            ],
          ),
          const SizedBox(height: 10),
          const Text('Animation', style: TextStyle(fontSize: 13)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final anim in _textAnimations)
                OptionChip(
                  label: anim,
                  selected: selected.animation == anim,
                  onTap: () async {
                    _pushUndo();
                    setState(() => selected.animation = anim);
                    await _save();
                  },
                ),
            ],
          ),
          PanelSlider(
            label: 'Size',
            value: selected.fontSize,
            min: 24,
            max: 96,
            valueLabel: selected.fontSize.round().toString(),
            onChanged: (v) => setState(() => selected.fontSize = v),
            onChangeEnd: (_) => _save(),
          ),
          PanelSlider(
            label: 'Starts',
            value: selected.startMs.toDouble().clamp(
              0,
              project.totalMs,
            ),
            min: 0,
            max: project.totalMs > 0 ? project.totalMs : 1,
            valueLabel: _fmt(selected.startMs.toDouble()),
            onChanged: (v) => setState(() {
              selected.startMs = v.round();
              if (selected.endMs <= selected.startMs) {
                selected.endMs = (selected.startMs + 1000)
                    .clamp(0, project.totalMs.round());
              }
            }),
            onChangeEnd: (_) => _save(),
          ),
          PanelSlider(
            label: 'Ends',
            value: selected.endMs.toDouble().clamp(
              0,
              project.totalMs,
            ),
            min: 0,
            max: project.totalMs > 0 ? project.totalMs : 1,
            valueLabel: _fmt(selected.endMs.toDouble()),
            onChanged: (v) => setState(() {
              selected.endMs = v.round();
              if (selected.endMs <= selected.startMs) {
                selected.startMs = math.max(0, selected.endMs - 1000);
              }
            }),
            onChangeEnd: (_) => _save(),
          ),
          const SizedBox(height: 6),
          _keyframeSection(
            keyframes: selected.keyframes,
            active: _activeKfText,
            onActive: (i) => setState(() => _activeKfText = i),
            onAdd: () => _addKeyframeForText(selected),
            startMs: selected.startMs,
            onDelete: () async {
              if (_activeKfText == null) return;
              _pushUndo();
              setState(() {
                selected.keyframes.removeAt(_activeKfText!);
                _activeKfText = null;
              });
              await _save();
            },
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () async {
              _pushUndo();
              setState(() {
                project.texts.removeAt(_selectedText!);
                _selectedText = null;
                _activeKfText = null;
              });
              await _save();
            },
            icon: const Icon(Icons.delete_outline, size: 18),
            label: const Text('Delete text'),
          ),
        ],
        if (project.texts.isNotEmpty) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            children: [
              for (var i = 0; i < project.texts.length; i++)
                OptionChip(
                  label: project.texts[i].text,
                  selected: _selectedText == i,
                  onTap: () => setState(() {
                    _selectedText = i;
                    _activeKfText = null;
                  }),
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _musicPanel() {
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
              const Icon(Icons.music_note, color: EdivisonTheme.accent),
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
                  _pushUndo();
                  setState(() {
                    project.musicPath = null;
                    project.musicName = null;
                    _musicSourcePath = null;
                  });
                  await _musicPlayer.stop();
                  await _save();
                },
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Text('Music volume', style: TextStyle(fontSize: 13)),
          Slider(
            value: project.musicVolume,
            min: 0,
            max: 1,
            onChanged: (v) {
              setState(() => project.musicVolume = v);
              _musicPlayer.setVolume(v);
            },
            onChangeEnd: (_) => _save(),
          ),
          PanelSlider(
            label: 'Trim start',
            value: project.musicTrimStartMs.toDouble(),
            min: 0,
            max: 60000,
            valueLabel:
                '${(project.musicTrimStartMs / 1000).toStringAsFixed(1)}s',
            onChanged: (v) =>
                setState(() => project.musicTrimStartMs = v.round()),
            onChangeEnd: (_) async {
              await _save();
              await _syncAudio(playing: _isPlaying);
            },
          ),
          PanelSlider(
            label: 'Starts at',
            value: project.musicOffsetMs.toDouble(),
            min: 0,
            max: 30000,
            valueLabel:
                '${(project.musicOffsetMs / 1000).toStringAsFixed(1)}s',
            onChanged: (v) =>
                setState(() => project.musicOffsetMs = v.round()),
            onChangeEnd: (_) async {
              await _save();
              await _syncAudio(playing: _isPlaying);
            },
          ),
          const Text(
            'Music plays in the preview too, synced to the playhead.',
            style: TextStyle(color: EdivisonTheme.textMuted, fontSize: 12),
          ),
        ],
        const SizedBox(height: 14),
        const PanelTitle('Voiceover'),
        if (project.voiceoverPath == null && !_recording)
          OutlinedButton.icon(
            onPressed: _toggleVoiceoverRecord,
            icon: const Icon(Icons.mic, size: 18),
            label: const Text('Record voiceover'),
          )
        else ...[
          Row(
            children: [
              Icon(
                _recording ? Icons.stop_circle : Icons.mic,
                color: _recording ? Colors.red : EdivisonTheme.accent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _recording
                      ? 'Recording… tap Stop when done.'
                      : 'Voiceover recorded',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              if (!_recording)
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () async {
                    _pushUndo();
                    setState(() {
                      project.voiceoverPath = null;
                      _voiceoverSourcePath = null;
                    });
                    await _voiceoverPlayer.stop();
                    await _save();
                  },
                ),
            ],
          ),
          if (_recording)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: ElevatedButton.icon(
                onPressed: _toggleVoiceoverRecord,
                icon: const Icon(Icons.stop),
                label: const Text('Stop recording'),
              ),
            )
          else
            PanelSlider(
              label: 'Volume',
              value: project.voiceoverVolume,
              min: 0,
              max: 1,
              onChanged: (v) {
                setState(() => project.voiceoverVolume = v);
                _voiceoverPlayer.setVolume(v);
              },
              onChangeEnd: (_) => _save(),
            ),
        ],
        if (project.audioTracks.isNotEmpty) ...[
          const SizedBox(height: 14),
          const PanelTitle('Detached audio tracks'),
          for (var i = 0; i < project.audioTracks.length; i++)
            Column(
              children: [
                Row(
                  children: [
                    const Icon(Icons.audio_file,
                        color: EdivisonTheme.accent, size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Track ${i + 1} • starts ${_fmt(project.audioTracks[i].startMs.toDouble())}',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 18),
                      onPressed: () async {
                        _pushUndo();
                        setState(() => project.audioTracks.removeAt(i));
                        await _ensureTrackPlayers();
                        await _save();
                      },
                    ),
                  ],
                ),
                PanelSlider(
                  label: 'Volume',
                  value: project.audioTracks[i].volume,
                  min: 0,
                  max: 1,
                  onChanged: (v) => setState(
                    () => project.audioTracks[i].volume = v,
                  ),
                  onChangeEnd: (_) => _save(),
                ),
              ],
            ),
        ],
      ],
    );
  }

  Widget _speedPanel(VideoClip clip) {
    final trimLen = clip.trimEndMs - clip.trimStartMs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const PanelTitle('Speed — this clip'),
        if (clip.speedSegments.isEmpty) ...[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final speed in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
                OptionChip(
                  label: '${speed}x',
                  selected: clip.speed == speed,
                  onTap: () async {
                    _pushUndo();
                    setState(() => clip.speed = speed);
                    await _controller?.setPlaybackSpeed(speed);
                    await _save();
                  },
                ),
            ],
          ),
          const SizedBox(height: 10),
          const Text(
            'Or split the clip into speed segments below.',
            style: TextStyle(color: EdivisonTheme.textMuted, fontSize: 12),
          ),
        ] else ...[
          const Text(
            'Speed segments (times are inside the trimmed clip). '
            'The single speed above is ignored while segments exist.',
            style: TextStyle(color: EdivisonTheme.textMuted, fontSize: 12),
          ),
          const SizedBox(height: 8),
          for (var i = 0; i < clip.speedSegments.length; i++)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${_fmt(clip.speedSegments[i].startMs.toDouble())} — '
                        '${_fmt(clip.speedSegments[i].endMs.toDouble())} • '
                        '${clip.speedSegments[i].speed}x',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 18),
                      onPressed: () async {
                        _pushUndo();
                        setState(() => clip.speedSegments.removeAt(i));
                        await _save();
                      },
                    ),
                  ],
                ),
                Slider(
                  value: clip.speedSegments[i].speed.clamp(0.25, 4.0),
                  min: 0.25,
                  max: 4.0,
                  divisions: 15,
                  label: '${clip.speedSegments[i].speed}x',
                  onChanged: (v) => setState(
                    () => clip.speedSegments[i] = SpeedSegment(
                      startMs: clip.speedSegments[i].startMs,
                      endMs: clip.speedSegments[i].endMs,
                      speed: v,
                    ),
                  ),
                  onChangeEnd: (_) => _save(),
                ),
              ],
            ),
        ],
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () async {
            // Split at the playhead (in trimmed-clip source ms).
            final localOut = _playheadMs - _clipStartMs(_selectedClip);
            final srcMs = clip
                .sourceMsAtOutput(localOut)
                .round()
                .clamp(300, trimLen - 300);
            if (srcMs <= 300 || srcMs >= trimLen - 300) {
              _snack('Move the playhead inside the clip to add a segment.');
              return;
            }
            _pushUndo();
            setState(() {
              final segs = clip.speedSegments;
              // Trim any segment containing srcMs, drop later ones.
              final kept = <SpeedSegment>[];
              for (final s in segs) {
                if (s.startMs >= srcMs) continue;
                if (s.endMs > srcMs) {
                  kept.add(SpeedSegment(
                    startMs: s.startMs,
                    endMs: srcMs,
                    speed: s.speed,
                  ));
                } else {
                  kept.add(s);
                }
              }
              kept.add(SpeedSegment(
                startMs: srcMs,
                endMs: trimLen,
                speed: 1.0,
              ));
              clip.speedSegments = kept;
            });
            await _save();
          },
          icon: const Icon(Icons.add, size: 18),
          label: const Text('Add segment at playhead'),
        ),
        if (clip.speedSegments.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: OutlinedButton.icon(
              onPressed: () async {
                _pushUndo();
                setState(() => clip.speedSegments = <SpeedSegment>[]);
                await _save();
              },
              icon: const Icon(Icons.clear, size: 18),
              label: const Text('Clear segments (use single speed)'),
            ),
          ),
      ],
    );
  }

  Widget _stickerPanel() {
    final selected =
        _selectedSticker != null && _selectedSticker! < project.stickers.length
            ? project.stickers[_selectedSticker!]
            : null;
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
                  _pushUndo();
                  final start = _playheadMs.round();
                  setState(() {
                    project.stickers.add(StickerItem(
                      emoji: emoji,
                      startMs: start,
                      endMs: (start + 3000)
                          .clamp(0, project.totalMs.round()),
                    ));
                    _selectedSticker = project.stickers.length - 1;
                    _activeKfSticker = null;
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
        if (selected != null) ...[
          const SizedBox(height: 12),
          PanelSlider(
            label: 'Size',
            value: selected.size,
            min: 60,
            max: 240,
            valueLabel: selected.size.round().toString(),
            onChanged: (v) => setState(() => selected.size = v),
            onChangeEnd: (_) => _save(),
          ),
          PanelSlider(
            label: 'Starts',
            value: selected.startMs.toDouble().clamp(0, project.totalMs),
            min: 0,
            max: project.totalMs > 0 ? project.totalMs : 1,
            valueLabel: _fmt(selected.startMs.toDouble()),
            onChanged: (v) => setState(() {
              selected.startMs = v.round();
              if (selected.endMs <= selected.startMs) {
                selected.endMs = (selected.startMs + 1000)
                    .clamp(0, project.totalMs.round());
              }
            }),
            onChangeEnd: (_) => _save(),
          ),
          PanelSlider(
            label: 'Ends',
            value: selected.endMs.toDouble().clamp(0, project.totalMs),
            min: 0,
            max: project.totalMs > 0 ? project.totalMs : 1,
            valueLabel: _fmt(selected.endMs.toDouble()),
            onChanged: (v) => setState(() {
              selected.endMs = v.round();
              if (selected.endMs <= selected.startMs) {
                selected.startMs = math.max(0, selected.endMs - 1000);
              }
            }),
            onChangeEnd: (_) => _save(),
          ),
          const SizedBox(height: 6),
          _keyframeSection(
            keyframes: selected.keyframes,
            active: _activeKfSticker,
            onActive: (i) => setState(() => _activeKfSticker = i),
            onAdd: () => _addKeyframeForSticker(selected),
            startMs: selected.startMs,
            onDelete: () async {
              if (_activeKfSticker == null) return;
              _pushUndo();
              setState(() {
                selected.keyframes.removeAt(_activeKfSticker!);
                _activeKfSticker = null;
              });
              await _save();
            },
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              OutlinedButton.icon(
                onPressed: () async {
                  _pushUndo();
                  setState(() {
                    project.stickers.removeAt(_selectedSticker!);
                    _selectedSticker = null;
                    _activeKfSticker = null;
                  });
                  await _save();
                },
                icon: const Icon(Icons.delete_outline, size: 18),
                label: const Text('Delete sticker'),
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

  Widget _overlayPanel() {
    final selected = _selectedOverlay != null &&
            _selectedOverlay! < project.overlays.length
        ? project.overlays[_selectedOverlay!]
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const PanelTitle('Overlay — picture in picture'),
        Row(
          children: [
            OutlinedButton.icon(
              onPressed: () => _addOverlay('video'),
              icon: const Icon(Icons.video_collection_outlined, size: 18),
              label: const Text('Add video'),
            ),
            const SizedBox(width: 10),
            OutlinedButton.icon(
              onPressed: () => _addOverlay('image'),
              icon: const Icon(Icons.image_outlined, size: 18),
              label: const Text('Add image'),
            ),
          ],
        ),
        const SizedBox(height: 6),
        const Text(
          'Video overlays show their first frame in the preview; the '
          'export plays the full video. Drag an overlay on the preview '
          'to move it, or drag its block on the Overlay lane.',
          style: TextStyle(
            color: EdivisonTheme.textMuted,
            fontSize: 12,
          ),
        ),
        if (selected != null) ...[
          const SizedBox(height: 12),
          Text(
            selected.isVideo ? 'Selected: video overlay' : 'Selected: image overlay',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          PanelSlider(
            label: 'Size',
            value: selected.widthFrac,
            min: 0.1,
            max: 1.0,
            valueLabel: '${(selected.widthFrac * 100).round()}%',
            onChanged: (v) =>
                setState(() => selected.widthFrac = v),
            onChangeEnd: (_) => _save(),
          ),
          PanelSlider(
            label: 'Starts',
            value: selected.startMs.toDouble().clamp(0, project.totalMs),
            min: 0,
            max: project.totalMs > 0 ? project.totalMs : 1,
            valueLabel: _fmt(selected.startMs.toDouble()),
            onChanged: (v) => setState(() {
              selected.startMs = v.round();
              if (selected.endMs <= selected.startMs) {
                selected.endMs = (selected.startMs + 1000)
                    .clamp(0, project.totalMs.round());
              }
            }),
            onChangeEnd: (_) => _save(),
          ),
          PanelSlider(
            label: 'Ends',
            value: selected.endMs.toDouble().clamp(0, project.totalMs),
            min: 0,
            max: project.totalMs > 0 ? project.totalMs : 1,
            valueLabel: _fmt(selected.endMs.toDouble()),
            onChanged: (v) => setState(() {
              selected.endMs = v.round();
              if (selected.endMs <= selected.startMs) {
                selected.startMs = math.max(0, selected.endMs - 1000);
              }
            }),
            onChangeEnd: (_) => _save(),
          ),
          if (selected.isVideo)
            PanelSlider(
              label: 'Volume',
              value: selected.volume,
              min: 0,
              max: 1,
              valueLabel: '${(selected.volume * 100).round()}%',
              onChanged: (v) => setState(() => selected.volume = v),
              onChangeEnd: (_) => _save(),
            ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () async {
              _pushUndo();
              setState(() {
                project.overlays.removeAt(_selectedOverlay!);
                _selectedOverlay = null;
              });
              await _save();
            },
            icon: const Icon(Icons.delete_outline, size: 18),
            label: const Text('Delete overlay'),
          ),
        ],
        if (project.overlays.isNotEmpty) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            children: [
              for (var i = 0; i < project.overlays.length; i++)
                OptionChip(
                  label:
                      '${project.overlays[i].isVideo ? 'Video' : 'Image'} ${i + 1}',
                  selected: _selectedOverlay == i,
                  onTap: () => setState(() {
                    _selectedOverlay = i;
                    _selectedText = null;
                    _selectedSticker = null;
                  }),
                ),
            ],
          ),
        ],
      ],
    );
  }
}
