import 'dart:io';
import 'dart:ui' as ui;

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Renders an emoji sticker to a transparent PNG file.
///
/// FFmpeg's drawtext cannot draw colour emoji, so stickers are rendered with
/// Flutter's own text engine (which can draw emoji) into a PNG, then
/// composited onto the video with FFmpeg's overlay filter at export time.
class StickerRenderer {
  StickerRenderer._();

  static Future<Directory> get _cacheDir async {
    final dir = await getTemporaryDirectory();
    final stickers = Directory(p.join(dir.path, 'edivison_stickers'));
    if (!await stickers.exists()) await stickers.create(recursive: true);
    return stickers;
  }

  /// Renders [emoji] at [sizePx] pixels into a PNG and returns its path.
  static Future<String?> renderEmoji(String emoji, double sizePx) async {
    final dir = await _cacheDir;
    final out = p.join(
      dir.path,
      'sticker_${emoji.hashCode}_${sizePx.toInt()}.png',
    );
    if (await File(out).exists()) return out;

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final builder = ui.ParagraphBuilder(
      ui.ParagraphStyle(fontSize: sizePx, textAlign: ui.TextAlign.center),
    )..addText(emoji);
    final paragraph = builder.build()
      ..layout(ui.ParagraphConstraints(width: sizePx * 2));
    canvas.drawParagraph(paragraph, ui.Offset.zero);
    final picture = recorder.endRecording();
    final image = await picture.toImage(
      (sizePx * 2).toInt(),
      sizePx.toInt() + 8,
    );
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    if (bytes == null) return null;
    await File(out).writeAsBytes(bytes.buffer.asUint8List());
    return out;
  }
}
