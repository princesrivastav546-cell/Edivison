import '../models/project.dart';

/// Undo/redo for the editor.
///
/// Every mutating action pushes a JSON snapshot of the whole [ProjectData]
/// (via [ProjectData.toJsonString]) before it changes anything. The stack
/// is capped at 30 entries. Undo/redo restore a snapshot into the *same*
/// [ProjectData] instance (so the editor's `widget.project` reference
/// stays valid) via [restoreInto].
class UndoStack {
  static const int maxSize = 30;

  final List<String> _undo = <String>[];
  final List<String> _redo = <String>[];

  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;

  /// Snapshot [project] before a mutation. Duplicate consecutive snapshots
  /// are ignored and redo history is cleared, as in a normal editor.
  void push(ProjectData project) {
    final snapshot = project.toJsonString();
    if (_undo.isNotEmpty && _undo.last == snapshot) return;
    _undo.add(snapshot);
    if (_undo.length > maxSize) _undo.removeAt(0);
    _redo.clear();
  }

  /// Returns the snapshot to restore, or null when there is nothing to
  /// undo. [current] (the pre-undo snapshot) is pushed onto the redo stack.
  String? undo(String current) {
    if (_undo.isEmpty) return null;
    _redo.add(current);
    return _undo.removeLast();
  }

  /// Returns the snapshot to restore, or null when there is nothing to
  /// redo. [current] is pushed back onto the undo stack.
  String? redo(String current) {
    if (_redo.isEmpty) return null;
    _undo.add(current);
    return _redo.removeLast();
  }

  void clear() {
    _undo.clear();
    _redo.clear();
  }

  /// Parses [json] (a [ProjectData.toJsonString] snapshot) and copies every
  /// field back into [target], replacing its clip/text/sticker/audio lists.
  static void restoreInto(ProjectData target, String json) {
    final snap = ProjectData.fromJsonString(json);
    target.name = snap.name;
    target.clips = snap.clips;
    target.texts = snap.texts;
    target.stickers = snap.stickers;
    target.musicPath = snap.musicPath;
    target.musicName = snap.musicName;
    target.musicVolume = snap.musicVolume;
    target.transition = snap.transition;
    target.exportHeight = snap.exportHeight;
    target.canvas = snap.canvas;
    target.rotation = snap.rotation;
    target.flipH = snap.flipH;
    target.flipV = snap.flipV;
    target.filterIntensity = snap.filterIntensity;
    target.brightness = snap.brightness;
    target.contrast = snap.contrast;
    target.saturation = snap.saturation;
    target.exportFps = snap.exportFps;
    target.exportBitrateKbps = snap.exportBitrateKbps;
    target.voiceoverPath = snap.voiceoverPath;
    target.voiceoverVolume = snap.voiceoverVolume;
    target.chromaColor = snap.chromaColor;
    target.chromaSimilarity = snap.chromaSimilarity;
    target.chromaBlend = snap.chromaBlend;
    target.musicTrimStartMs = snap.musicTrimStartMs;
    target.musicOffsetMs = snap.musicOffsetMs;
    target.audioTracks = snap.audioTracks;
  }
}
