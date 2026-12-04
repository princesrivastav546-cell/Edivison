import 'dart:io';
import 'dart:ui' as ui;

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Renders an emoji sticker to a transparent PNG file.
///
/// The hardware text renderer cannot draw colour emoji, so stickers are
/// rendered with Flutter's own text engine (which can draw emoji) into a
/// PNG, then composited onto the video by the hardware engine at export time.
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
    // Crop tightly to the glyph (P0-7): the paragraph is laid out in a
    // box 2x the emoji size, so the visible glyph occupies only part of
    // it. A padded PNG shifts the sticker in export, because the overlay
    // filter anchors on the PNG's edges while the eye anchors on the
    // glyph. Measure the glyph and re-draw it shifted so the PNG bounds
    // == the glyph bounds; the export's centre anchor then lands on the
    // visible emoji.
    final glyphW = paragraph.longestLine;
    final glyphH = paragraph.height;
    final cropW = glyphW > 0 ? glyphW.ceil() : (sizePx * 2).toInt();
    final cropH = glyphH > 0 ? glyphH.ceil() : sizePx.toInt() + 8;
    final xShift = (sizePx * 2 - glyphW) / 2;
    canvas.translate(-xShift, 0);
    canvas.drawParagraph(paragraph, ui.Offset.zero);
    final picture = recorder.endRecording();
    final image = await picture.toImage(cropW, cropH);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    if (bytes == null) return null;
    await File(out).writeAsBytes(bytes.buffer.asUint8List());
    return out;
  }
}
