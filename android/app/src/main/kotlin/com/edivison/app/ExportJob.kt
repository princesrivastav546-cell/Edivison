package com.edivison.app

import kotlin.math.max
import kotlin.math.min

// ---------------------------------------------------------------------------
// Defensive Map accessors for MethodChannel data.
// Dart numbers may arrive as Int, Long or Double; strings/bools may be null.
// ---------------------------------------------------------------------------

internal fun Map<String, Any?>.int(key: String, default: Int = 0): Int =
    (this[key] as? Number)?.toInt() ?: default

internal fun Map<String, Any?>.long(key: String, default: Long = 0L): Long =
    (this[key] as? Number)?.toLong() ?: default

internal fun Map<String, Any?>.double(key: String, default: Double = 0.0): Double =
    (this[key] as? Number)?.toDouble() ?: default

internal fun Map<String, Any?>.bool(key: String, default: Boolean = false): Boolean =
    this[key] as? Boolean ?: default

internal fun Map<String, Any?>.string(key: String, default: String = ""): String =
    this[key] as? String ?: default

@Suppress("UNCHECKED_CAST")
internal fun Map<String, Any?>.obj(key: String): Map<String, Any?>? =
    this[key] as? Map<String, Any?>

@Suppress("UNCHECKED_CAST")
internal fun Map<String, Any?>.list(key: String): List<Map<String, Any?>> =
    (this[key] as? List<*>)?.filterIsInstance<Map<String, Any?>>() ?: emptyList()

internal fun Map<String, Any?>.doubleList(key: String): List<Double> =
    (this[key] as? List<*>)?.mapNotNull { (it as? Number)?.toDouble() } ?: emptyList()

internal val IDENTITY_16: List<Double> = listOf(
    1.0, 0.0, 0.0, 0.0,
    0.0, 1.0, 0.0, 0.0,
    0.0, 0.0, 1.0, 0.0,
    0.0, 0.0, 0.0, 1.0,
)

// ---------------------------------------------------------------------------
// Job model. Parsed defensively from the Map the Dart side sends over the
// MethodChannel (see lib/services/hardware_export.dart _buildJob).
//
// IMPORTANT (agreed with the Dart side):
//  - Text/sticker/overlay times are already adjusted for the transition
//    overlap by Dart (adjustMs); the engine uses them exactly as given.
//  - Text fontSize and sticker size are already in export pixels
//    (scaled by exportHeight / 1080, min 24); the engine does NOT rescale.
//  - transition.durationMs is the overlap Dart computed
//    (min(500, shortestClipOutputMs * 0.5)); totalMs is the final
//    overlap-adjusted timeline length.
//  - colorMatrix (16 doubles, row-major) + colorOffset (4 doubles) are in
//    0..255 colour space (FilterPreset.combinedMatrix); the engine applies
//    out = matrix * in + offset per pixel, with offsets divided by 255 in
//    the shader's 0..1 space.
// ---------------------------------------------------------------------------

data class SpeedSegment(val startMs: Int, val endMs: Int, val speed: Double)

/** One piece of a speed curve: trimmed-clip source ms [startMs, endMs) at [speed]. */
data class SpeedPiece(val startMs: Int, val endMs: Int, val speed: Double)

data class Keyframe(
    val timeMs: Int,
    val x: Double?,
    val y: Double?,
    val scale: Double?,
    val opacity: Double?,
)

class ClipJob(map: Map<String, Any?>) {
    val path: String = map.string("path")
    val trimStartMs: Int = map.int("trimStartMs")
    val trimEndMs: Int = map.int("trimEndMs")
    val speed: Double = map.double("speed", 1.0).let { if (it <= 0.0) 1.0 else it }
    val speedSegments: List<SpeedSegment> = map.list("speedSegments").map {
        SpeedSegment(it.int("startMs"), it.int("endMs"), it.double("speed", 1.0))
    }
    val reverse: Boolean = map.bool("reverse")
    val freezeMs: Int = max(0, map.int("freezeMs"))
    val volume: Double = map.double("volume", 1.0)
    val muted: Boolean = map.bool("muted")
    val fadeInMs: Int = max(0, map.int("fadeInMs"))
    val fadeOutMs: Int = max(0, map.int("fadeOutMs"))
    val filterId: String = map.string("filterId", "none")
    val colorMatrix: List<Double> =
        map.doubleList("colorMatrix").let { if (it.size == 16) it else IDENTITY_16 }
    val colorOffset: List<Double> =
        map.doubleList("colorOffset").let { if (it.size == 4) it else listOf(0.0, 0.0, 0.0, 0.0) }
    val chromaKey: Boolean = map.bool("chromaKey")

    /** Length of the trimmed clip in milliseconds, before any speed change. */
    val trimmedMs: Int get() = max(0, trimEndMs - trimStartMs)

    /**
     * The (startMs, endMs, speed) pieces that cover the trimmed range.
     * Gaps between speed segments play at the clip's plain [speed].
     * Mirrors _speedPieces() in video_export.dart.
     */
    val speedPieces: List<SpeedPiece>
        get() {
            val trimmed = trimmedMs
            if (speedSegments.isEmpty()) return listOf(SpeedPiece(0, trimmed, speed))
            val segs = speedSegments.sortedBy { it.startMs }
            val pieces = ArrayList<SpeedPiece>()
            var coveredUntil = 0
            for (seg in segs) {
                val s = seg.startMs.coerceIn(0, trimmed)
                val e = seg.endMs.coerceIn(0, trimmed)
                if (e <= s) continue
                if (s > coveredUntil) pieces.add(SpeedPiece(coveredUntil, s, speed))
                pieces.add(SpeedPiece(s, e, seg.speed.coerceIn(0.25, 4.0)))
                if (e > coveredUntil) coveredUntil = e
            }
            if (coveredUntil < trimmed) pieces.add(SpeedPiece(coveredUntil, trimmed, speed))
            return if (pieces.isEmpty()) listOf(SpeedPiece(0, trimmed, speed)) else pieces
        }

    /**
     * Length of the clip after trimming, speed changes and the freeze hold.
     * This is the clip's length on the export timeline.
     * Mirrors VideoClip.outputMs in project.dart.
     */
    val outputMs: Double
        get() {
            var total = 0.0
            if (speedSegments.isEmpty()) {
                total = trimmedMs / speed
            } else {
                val segs = speedSegments.sortedBy { it.startMs }
                var coveredUntil = 0
                for (seg in segs) {
                    val s = seg.startMs.coerceIn(0, trimmedMs)
                    val e = seg.endMs.coerceIn(0, trimmedMs)
                    if (e <= s) continue
                    if (s > coveredUntil) total += (s - coveredUntil) / speed
                    total += (e - s) / seg.speed.coerceIn(0.25, 4.0)
                    if (e > coveredUntil) coveredUntil = e
                }
                if (coveredUntil < trimmedMs) total += (trimmedMs - coveredUntil) / speed
            }
            return total + freezeMs
        }

    /**
     * Source offset (ms inside the trimmed clip, 0 == [trimStartMs]) that
     * plays at [outMs] ms of output (post-speed, post-freeze) time.
     * The first [freezeMs] of output is the frozen first frame (source 0).
     * Mirrors VideoClip.sourceMsAtOutput in project.dart.
     */
    fun sourceMsAtOutput(outMs: Double): Double {
        val o = outMs - freezeMs
        if (o <= 0) return 0.0
        return sourceOffsetAtOutputMs(o)
    }

    /**
     * Same walk as [sourceMsAtOutput] but without the freeze hold: source
     * offset for [o] ms into the speed-adjusted segment. Used by the audio
     * speed mapping and by the reverse lookup (a reversed clip at segment
     * time x shows the forward frame at segment time segLen - x).
     */
    fun sourceOffsetAtOutputMs(o: Double): Double {
        if (speedSegments.isEmpty()) {
            return (o * speed).coerceIn(0.0, trimmedMs.toDouble())
        }
        val segs = speedSegments.sortedBy { it.startMs }
        var coveredUntil = 0
        var outAcc = 0.0
        for (seg in segs) {
            val s = seg.startMs.coerceIn(0, trimmedMs)
            val e = seg.endMs.coerceIn(0, trimmedMs)
            if (e <= s) continue
            if (s > coveredUntil) {
                val gapOut = (s - coveredUntil) / speed
                if (o < outAcc + gapOut) return coveredUntil + (o - outAcc) * speed
                outAcc += gapOut
            }
            val sp = seg.speed.coerceIn(0.25, 4.0)
            val segOut = (e - s) / sp
            if (o < outAcc + segOut) return s + (o - outAcc) * sp
            outAcc += segOut
            if (e > coveredUntil) coveredUntil = e
        }
        if (coveredUntil < trimmedMs) {
            return (coveredUntil + (o - outAcc) * speed).coerceIn(0.0, trimmedMs.toDouble())
        }
        return trimmedMs.toDouble()
    }
}

class TextJob(map: Map<String, Any?>) {
    val text: String = map.string("text")
    val fontPath: String = map.string("fontPath")
    /** Already in export pixels (Dart scaled by exportHeight / 1080, min 24). */
    val fontSize: Double = map.double("fontSize", 48.0)
    val color: Int = map.int("color", -1) // ARGB, may be negative as a signed int
    val x: Double = map.double("x", 0.5)
    val y: Double = map.double("y", 0.12)
    val startMs: Double = map.double("startMs")
    val endMs: Double = map.double("endMs")
    val animation: String = map.string("animation", "none")
    val keyframes: List<Keyframe> = map.list("keyframes").map {
        Keyframe(
            it.int("timeMs"),
            (it["x"] as? Number)?.toDouble(),
            (it["y"] as? Number)?.toDouble(),
            (it["scale"] as? Number)?.toDouble(),
            (it["opacity"] as? Number)?.toDouble(),
        )
    }
}

class StickerJob(map: Map<String, Any?>) {
    val imagePath: String = map.string("imagePath")
    val x: Double = map.double("x", 0.5)
    val y: Double = map.double("y", 0.5)
    /** Rendered PNG pixel size (Dart rendered at size * exportHeight / 1080). */
    val size: Double = map.double("size", 120.0)
    val startMs: Double = map.double("startMs")
    val endMs: Double = map.double("endMs")
    val keyframes: List<Keyframe> = map.list("keyframes").map {
        Keyframe(
            it.int("timeMs"),
            (it["x"] as? Number)?.toDouble(),
            (it["y"] as? Number)?.toDouble(),
            (it["scale"] as? Number)?.toDouble(),
            (it["opacity"] as? Number)?.toDouble(),
        )
    }
}

class OverlayJob(map: Map<String, Any?>) {
    val path: String = map.string("path")
    val isVideo: Boolean = map.bool("isVideo")
    val x: Double = map.double("x", 0.5)
    val y: Double = map.double("y", 0.5)
    val widthFrac: Double = map.double("widthFrac", 0.4)
    val startMs: Double = map.double("startMs")
    val endMs: Double = map.double("endMs")
    val volume: Double = map.double("volume", 0.8)
}

class MusicJob(map: Map<String, Any?>) {
    val path: String = map.string("path")
    val volume: Double = map.double("volume", 0.7)
    val trimStartMs: Int = map.int("trimStartMs")
    val offsetMs: Int = map.int("offsetMs")
}

class VoiceoverJob(map: Map<String, Any?>) {
    val path: String = map.string("path")
    val volume: Double = map.double("volume", 1.0)
}

class AudioTrackJob(map: Map<String, Any?>) {
    val path: String = map.string("path")
    val startMs: Int = map.int("startMs")
    val volume: Double = map.double("volume", 1.0)
    val trimStartMs: Int = map.int("trimStartMs")
    val trimEndMs: Int = map.int("trimEndMs")
}

class ExportJob(map: Map<String, Any?>) {
    val outputWidth: Int = map.int("outputWidth")
    val outputHeight: Int = map.int("outputHeight")
    val fps: Int = map.int("fps", 30).let { if (it <= 0) 30 else it }
    val bitrateKbps: Int = map.int("bitrateKbps")
    val totalMs: Double = map.double("totalMs")
    val rotation: Int = map.int("rotation")
    val flipH: Boolean = map.bool("flipH")
    val flipV: Boolean = map.bool("flipV")

    val transitionType: String = map.obj("transition")?.string("type", "none") ?: "none"
    val transitionDurationMs: Double =
        map.obj("transition")?.double("durationMs") ?: 0.0

    val chromaColor: Int = map.obj("chroma")?.int("color", 0xFF00FF00.toInt()) ?: 0xFF00FF00.toInt()
    val chromaSimilarity: Double = map.obj("chroma")?.double("similarity", 0.3) ?: 0.3
    val chromaBlend: Double = map.obj("chroma")?.double("blend", 0.1) ?: 0.1

    val clips: List<ClipJob> = map.list("clips").map { ClipJob(it) }
    val texts: List<TextJob> = map.list("texts").map { TextJob(it) }
    val stickers: List<StickerJob> = map.list("stickers").map { StickerJob(it) }
    val overlays: List<OverlayJob> = map.list("overlays").map { OverlayJob(it) }
    val music: MusicJob? = map.obj("music")?.let { MusicJob(it) }
    val voiceover: VoiceoverJob? = map.obj("voiceover")?.let { VoiceoverJob(it) }
    val audioTracks: List<AudioTrackJob> =
        map.list("audioTracks").map { AudioTrackJob(it) }

    /**
     * Overlap per clip boundary in ms. Dart already computed it and sends
     * it as transition.durationMs (min(500, shortestClipOutputMs * 0.5));
     * fall back to the same formula when it is missing.
     */
    val overlapMs: Double
        get() {
            if (transitionType == "none" || clips.size < 2) return 0.0
            if (transitionDurationMs > 0) return transitionDurationMs
            val shortest = clips.minOfOrNull { it.outputMs } ?: return 0.0
            return min(500.0, shortest * 0.5)
        }

    /** Sum of clip output lengths, before the transition overlap is applied. */
    val sumOutputMs: Double get() = clips.sumOf { it.outputMs }

    /** Final timeline length. Dart sends it; recompute when it is missing. */
    val effectiveTotalMs: Double
        get() {
            if (totalMs > 0) return totalMs
            if (clips.isEmpty()) return 0.0
            return sumOutputMs - overlapMs * (clips.size - 1)
        }

    /** Start time of each clip on the output timeline. */
    val clipStarts: List<Double>
        get() {
            val starts = ArrayList<Double>(clips.size)
            var t = 0.0
            for (clip in clips) {
                starts.add(t)
                t += clip.outputMs - overlapMs
            }
            return starts
        }
}

/**
 * Linear interpolation over keyframes for one property, mirroring
 * _keyframeExpr() in video_export.dart: points are (seconds since the
 * overlay start, value); fewer than 2 values means the overlay is static
 * at [base]; a base point is inserted at t=0 when the first keyframe is
 * later than 0; values hold after the last keyframe.
 */
fun evalKeyframes(points: List<Pair<Double, Double>>, base: Double, tSec: Double): Double {
    if (points.size < 2) return base
    val sorted = points.sortedBy { it.first }
    val deduped = ArrayList<Pair<Double, Double>>(sorted.size)
    for (p in sorted) {
        if (deduped.isNotEmpty() && deduped.last().first == p.first) {
            deduped[deduped.lastIndex] = p // same instant: last one wins
        } else {
            deduped.add(p)
        }
    }
    if (deduped.size < 2) return base
    val pts = deduped.toMutableList()
    if (pts.first().first > 0) pts.add(0, 0.0 to base)
    if (tSec <= pts.first().first) return pts.first().second
    for (i in 0 until pts.size - 1) {
        val a = pts[i]
        val b = pts[i + 1]
        if (tSec < b.first) {
            val span = b.first - a.first
            return if (span > 0) a.second + (b.second - a.second) * (tSec - a.first) / span
            else b.second
        }
    }
    return pts.last().second
}

/** Keyframe points for one property of a text/sticker overlay. */
fun keyframePoints(
    keyframes: List<Keyframe>,
    pick: (Keyframe) -> Double?,
): List<Pair<Double, Double>> =
    keyframes.mapNotNull { k ->
        val v = pick(k) ?: return@mapNotNull null
        (k.timeMs / 1000.0) to v
    }
