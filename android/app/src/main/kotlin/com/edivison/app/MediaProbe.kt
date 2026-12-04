package com.edivison.app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/** Thrown when a file cannot be probed at all. The plugin turns this into a
 * MethodChannel error with code "PROBE_FAILED". */
class ProbeException(message: String) : Exception(message)

data class MediaInfo(
    val durationMs: Long,
    val width: Int,
    val height: Int,
    val rotation: Int,
    val hasAudio: Boolean,
    val audioMime: String?,
    val audioSampleRate: Int,
    val audioChannels: Int,
)

/**
 * Media probing and the small media utilities the editor UI uses
 * (thumbnails, waveforms, audio extraction), plus the hardware preflight
 * check. Everything here is best-effort except [probe], which throws
 * [ProbeException] for a missing or unreadable file.
 */
object MediaProbe {

    // ------------------------------------------------------------------
    // probeMedia
    // ------------------------------------------------------------------

    fun probe(path: String): MediaInfo {
        val file = File(path)
        if (!file.exists()) throw ProbeException("File not found: $path")
        val retriever = MediaMetadataRetriever()
        try {
            try {
                retriever.setDataSource(path)
            } catch (e: Exception) {
                throw ProbeException("Could not read media file: ${e.message ?: path}")
            }
            val duration =
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                    ?.toLongOrNull() ?: 0L
            // Coded (unrotated) dimensions, like ffprobe; the rotation is
            // reported separately so the engine can apply it itself.
            val w =
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
                    ?.toIntOrNull() ?: 0
            val h =
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
                    ?.toIntOrNull() ?: 0
            val rot =
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                    ?.toIntOrNull() ?: 0
            var hasAudio = false
            var mime: String? = null
            var rate = 0
            var channels = 0
            val extractor = MediaExtractor()
            try {
                extractor.setDataSource(path)
                for (i in 0 until extractor.trackCount) {
                    val fmt = extractor.getTrackFormat(i)
                    val m = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                    if (m.startsWith("audio/")) {
                        hasAudio = true
                        mime = m
                        rate = if (fmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                            fmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        } else {
                            0
                        }
                        channels = if (fmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                            fmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        } else {
                            0
                        }
                        break
                    }
                }
            } catch (_: Exception) {
                // Audio info is best-effort; a video-only result is still useful.
            } finally {
                extractor.release()
            }
            return MediaInfo(duration, w, h, rot, hasAudio, mime, rate, channels)
        } finally {
            try {
                retriever.release()
            } catch (_: Exception) {
            }
        }
    }

    // ------------------------------------------------------------------
    // makeThumbnail
    // ------------------------------------------------------------------

    fun makeThumbnail(path: String, atMs: Int, outPath: String): Boolean {
        if (!File(path).exists() || outPath.isEmpty()) return false
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(path)
            // The 1-arg form is equivalent to OPTION_CLOSEST_SYNC and is
            // available since API 1 (the 2-arg form needs API 27).
            val bmp = retriever.getFrameAtTime(atMs * 1000L) ?: return false
            try {
                File(outPath).parentFile?.mkdirs()
                FileOutputStream(outPath).use { out ->
                    if (!bmp.compress(Bitmap.CompressFormat.JPEG, 85, out)) return false
                }
            } finally {
                bmp.recycle()
            }
            val f = File(outPath)
            return f.exists() && f.length() > 0
        } catch (_: Exception) {
            return false
        } finally {
            try {
                retriever.release()
            } catch (_: Exception) {
            }
        }
    }

    // ------------------------------------------------------------------
    // makeWaveform
    // ------------------------------------------------------------------

    fun makeWaveform(path: String, outPath: String, width: Int, height: Int): Boolean {
        if (!File(path).exists() || outPath.isEmpty() || width <= 0 || height <= 0) {
            return false
        }
        val pcm = try {
            AudioMixer.decodeToPcm(path, 0, 0)
        } catch (_: Exception) {
            null
        } ?: return false
        if (pcm.isEmpty()) return false
        val frames = pcm.size / 2
        val bmp = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        try {
            val canvas = Canvas(bmp)
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.parseColor("#9C7B54")
                style = Paint.Style.FILL
            }
            val midY = height / 2f
            val samplesPerCol = max(1, frames / width)
            for (x in 0 until width) {
                val start = x * samplesPerCol
                val end = min(frames, start + samplesPerCol)
                var peak = 0
                var i = start * 2
                val endI = end * 2
                while (i < endI) {
                    val a = abs(pcm[i].toInt())
                    if (a > peak) peak = a
                    val b = abs(pcm[i + 1].toInt())
                    if (b > peak) peak = b
                    i += 2
                }
                val amp = peak / 32768f
                val barH = max(1f, amp * height)
                canvas.drawRect(
                    x.toFloat(), midY - barH / 2f,
                    x + 1f, midY + barH / 2f,
                    paint,
                )
            }
            File(outPath).parentFile?.mkdirs()
            FileOutputStream(outPath).use { out ->
                if (!bmp.compress(Bitmap.CompressFormat.PNG, 100, out)) return false
            }
        } catch (_: Exception) {
            return false
        } finally {
            bmp.recycle()
        }
        val f = File(outPath)
        return f.exists() && f.length() > 0
    }

    // ------------------------------------------------------------------
    // extractAudio
    // ------------------------------------------------------------------

    fun extractAudio(path: String, outPath: String): Boolean {
        if (!File(path).exists() || outPath.isEmpty()) return false
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(path)
            var audioTrack = -1
            var mime: String? = null
            for (i in 0 until extractor.trackCount) {
                val m = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)
                if (m != null && m.startsWith("audio/")) {
                    audioTrack = i
                    mime = m
                    break
                }
            }
            if (audioTrack < 0) return false
            File(outPath).parentFile?.mkdirs()
            if (mime == "audio/mp4a-latm") {
                return remuxAac(extractor, audioTrack, outPath)
            }
            // Any other codec: decode to PCM and re-encode as AAC.
            val pcm = AudioMixer.decodeToPcm(path, 0, 0) ?: return false
            return AudioMixer.encodePcmToAacFile(pcm, outPath)
        } catch (_: Exception) {
            return false
        } finally {
            extractor.release()
        }
    }

    /** Copy an AAC track into a new .m4a/mp4 without re-encoding. */
    private fun remuxAac(extractor: MediaExtractor, track: Int, outPath: String): Boolean {
        extractor.selectTrack(track)
        val muxer = MediaMuxer(outPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        var started = false
        try {
            val trackIndex = muxer.addTrack(extractor.getTrackFormat(track))
            muxer.start()
            started = true
            val buf = ByteBuffer.allocate(256 * 1024)
            val info = MediaCodec.BufferInfo()
            while (true) {
                val n = extractor.readSampleData(buf, 0)
                if (n < 0) break
                buf.position(0)
                buf.limit(n)
                info.set(0, n, extractor.sampleTime, extractor.sampleFlags)
                muxer.writeSampleData(trackIndex, buf, info)
                extractor.advance()
            }
        } catch (_: Exception) {
            return false
        } finally {
            try {
                if (started) muxer.stop()
            } catch (_: Exception) {
            }
            muxer.release()
        }
        val f = File(outPath)
        return f.exists() && f.length() > 0
    }

    // ------------------------------------------------------------------
    // preflight
    // ------------------------------------------------------------------

    /**
     * Proves the hardware pipeline works: finds a video/avc encoder (and
     * decoder), configures a 320x240 encoder, draws a few black frames
     * through EGL onto its input surface and muxes the result to a temp
     * file. Returns {supported, encoder, reason}; never throws.
     */
    fun preflight(context: Context): Map<String, Any?> {
        val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
        var encoderName: String? = null
        var hasDecoder = false
        for (info in list.codecInfos) {
            for (type in info.supportedTypes) {
                if (type.equals("video/avc", ignoreCase = true)) {
                    if (info.isEncoder && encoderName == null) encoderName = info.name
                    if (!info.isEncoder) hasDecoder = true
                }
            }
        }
        if (encoderName == null) {
            return mapOf(
                "supported" to false,
                "encoder" to null,
                "reason" to "This phone has no H.264 video encoder, so exports cannot run.",
            )
        }
        if (!hasDecoder) {
            return mapOf(
                "supported" to false,
                "encoder" to encoderName,
                "reason" to "This phone has no H.264 video decoder, so exports cannot run.",
            )
        }
        val tmp = File(context.cacheDir, "edivison_preflight_${System.currentTimeMillis()}.mp4")
        var encoder: MediaCodec? = null
        var muxer: MediaMuxer? = null
        var renderer: GlRenderer? = null
        var muxerStarted = false
        try {
            val format = MediaFormat.createVideoFormat("video/avc", 320, 240)
            format.setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
            )
            format.setInteger(MediaFormat.KEY_BIT_RATE, 500_000)
            format.setInteger(MediaFormat.KEY_FRAME_RATE, 30)
            format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            encoder = MediaCodec.createByCodecName(encoderName)
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            val inputSurface = encoder.createInputSurface()
            encoder.start()
            renderer = GlRenderer()
            renderer.init(inputSurface, 320, 240)
            for (i in 0 until 5) {
                renderer.clearBlack()
                renderer.present(i * 1_000_000_000L / 30)
            }
            encoder.signalEndOfInputStream()
            muxer = MediaMuxer(tmp.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            var trackIndex = -1
            var wroteBytes = 0
            val info = MediaCodec.BufferInfo()
            val deadline = System.currentTimeMillis() + 10_000
            while (System.currentTimeMillis() < deadline) {
                val idx = encoder.dequeueOutputBuffer(info, 10_000)
                if (idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    trackIndex = muxer.addTrack(encoder.outputFormat)
                    muxer.start()
                    muxerStarted = true
                } else if (idx >= 0) {
                    val buf = encoder.getOutputBuffer(idx)
                    if (buf != null && info.size > 0 &&
                        (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 &&
                        trackIndex >= 0
                    ) {
                        buf.position(info.offset)
                        buf.limit(info.offset + info.size)
                        muxer.writeSampleData(trackIndex, buf, info)
                        wroteBytes += info.size
                    }
                    encoder.releaseOutputBuffer(idx, false)
                    if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) break
                }
            }
            val ok = wroteBytes > 0 && tmp.exists() && tmp.length() > 0
            return if (ok) {
                mapOf("supported" to true, "encoder" to encoderName, "reason" to null)
            } else {
                mapOf(
                    "supported" to false,
                    "encoder" to encoderName,
                    "reason" to "The video encoder started but produced no output. " +
                        "Try closing the app completely and exporting again.",
                )
            }
        } catch (e: Exception) {
            return mapOf(
                "supported" to false,
                "encoder" to encoderName,
                "reason" to "Video encoding could not start on this phone " +
                    "(${e.message ?: e.javaClass.simpleName}). " +
                    "Try closing the app completely and exporting again.",
            )
        } finally {
            try {
                renderer?.release()
            } catch (_: Exception) {
            }
            try {
                encoder?.stop()
            } catch (_: Exception) {
            }
            try {
                encoder?.release()
            } catch (_: Exception) {
            }
            try {
                if (muxerStarted) muxer?.stop()
            } catch (_: Exception) {
            }
            try {
                muxer?.release()
            } catch (_: Exception) {
            }
            try {
                if (tmp.exists()) tmp.delete()
            } catch (_: Exception) {
            }
        }
    }
}
