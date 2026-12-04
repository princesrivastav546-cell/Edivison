import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../theme.dart';

/// Full-screen player used by the fullscreen button in the editor.
///
/// Unlike the first version, this one honours the clip's trim: playback
/// starts at [startMs] and pauses when it reaches [trimEndMs]. It plays the
/// raw source (no filters/overlays/speed) — the "Trimmed preview" chip says
/// so — but it never plays past the trim any more.
class FullscreenPlayer extends StatefulWidget {
  const FullscreenPlayer({
    super.key,
    required this.path,
    required this.startMs,
    required this.trimEndMs,
  });

  final String path;
  final int startMs;
  final int trimEndMs;

  @override
  State<FullscreenPlayer> createState() => _FullscreenPlayerState();
}

class _FullscreenPlayerState extends State<FullscreenPlayer> {
  VideoPlayerController? _controller;
  bool _loadFailed = false;
  bool _reachedTrimEnd = false;

  @override
  void initState() {
    super.initState();
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    _init();
  }

  Future<void> _init() async {
    setState(() {
      _loadFailed = false;
      _reachedTrimEnd = false;
    });
    final controller = VideoPlayerController.file(File(widget.path));
    try {
      await controller.initialize();
    } catch (_) {
      await controller.dispose();
      if (mounted) setState(() => _loadFailed = true);
      return;
    }
    controller.addListener(_onUpdate);
    await controller.seekTo(
      Duration(milliseconds: widget.startMs.clamp(0, widget.trimEndMs)),
    );
    await controller.play();
    if (mounted) setState(() => _controller = controller);
  }

  void _onUpdate() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (widget.trimEndMs > 0 &&
        controller.value.position.inMilliseconds >= widget.trimEndMs) {
      controller.pause();
      controller.seekTo(Duration(milliseconds: widget.trimEndMs));
      if (mounted && !_reachedTrimEnd) {
        setState(() => _reachedTrimEnd = true);
      }
    }
  }

  @override
  void dispose() {
    _controller?.removeListener(_onUpdate);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        onTap: () {
          if (controller == null || _loadFailed) return;
          if (controller.value.isPlaying) {
            controller.pause();
          } else {
            if (_reachedTrimEnd) {
              controller.seekTo(Duration(milliseconds: widget.startMs));
              setState(() => _reachedTrimEnd = false);
            }
            controller.play();
          }
          setState(() {});
        },
        child: Stack(
          children: [
            Center(
              child: _loadFailed
                  ? _errorState()
                  : controller != null && controller.value.isInitialized
                      ? AspectRatio(
                          aspectRatio: controller.value.aspectRatio,
                          child: VideoPlayer(controller),
                        )
                      : const CircularProgressIndicator(
                          color: EdivisonTheme.accent,
                        ),
            ),
            Positioned(
              top: 16,
              left: 16,
              child: IconButton(
                icon: const Icon(Icons.close, color: Colors.white),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ),
            if (!_loadFailed)
              Positioned(
                top: 16,
                right: 16,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.85),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    _reachedTrimEnd
                        ? 'End of trim'
                        : 'Trimmed preview',
                    style: const TextStyle(
                      fontSize: 12,
                      color: EdivisonTheme.accentDark,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _errorState() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.broken_image_outlined,
            color: Colors.white70, size: 48),
        const SizedBox(height: 12),
        const Text(
          'Could not open this video.',
          style: TextStyle(color: Colors.white),
        ),
        const SizedBox(height: 12),
        ElevatedButton(
          onPressed: _init,
          child: const Text('Retry'),
        ),
      ],
    );
  }
}
