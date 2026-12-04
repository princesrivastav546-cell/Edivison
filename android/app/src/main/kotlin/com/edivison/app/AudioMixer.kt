package com.edivison.app

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Audio for the hardware export. Every audio source is decoded up front to
 * PCM 16-bit 44.1 kHz stereo, mapped through its speed curve / reverse /
 * trim, mixed by summing, and AAC-encoded once. The mixed AAC samples are
 * returned in timestamp order so the exporter can merge them with the
 * video samples into the muxer.
 *
 * All decoding is done with MediaCodec; no FFmpeg, no extra dependencies.
 */
object AudioMixer {
    const val SAMPLE_RATE = 44100
    const val CHANNELS = 2

    // ------------------------------------------------------------------
    // Decoding
    // ------------------------------------------------------------------

    /**
     * Decodes the audio track of [path] to PCM 16-bit 44.1 kHz stereo.
     * Only the [trimStartMs, trimEndMs) range is kept (trimEndMs <= 0
     * means "to the end of the file"). Returns null when the file has no
     * audio track. Sample-accurate within each decoded chunk.
     * [isCancelled] is polled in the decode loop; when it returns true
     * the decode aborts with [ExportCancelledException].
     */
    fun decodeToPcm(
        path: String,
        trimStartMs: Int,
        trimEndMs: Int,
        isCancelled: (() -> Boolean)? = null,
    ): ShortArray? {
        val file = File(path)
        if (!file.exists()) return null
        val extractor = MediaExtractor()
        var decoder: MediaCodec? = null
        try {
            extractor.setDataSource(path)
            var track = -1
            var mime: String? = null
            for (i in 0 until extractor.trackCount) {
                val m = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)
                if (m != null && m.startsWith("audio/")) {
                    track = i
                    mime = m
                    break
                }
            }
            if (track < 0 || mime == null) return null
            val format = extractor.getTrackFormat(track)
            extractor.selectTrack(track)
            if (trimStartMs > 0) {
                extractor.seekTo(trimStartMs * 1000L, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            }
            decoder = MediaCodec.createDecoderByType(mime)
            decoder.configure(format, null, null, 0)
            decoder.start()

            val chunks = ArrayList<ShortArray>()
            var inputEos = false
            var outputEos = false
            val info = MediaCodec.BufferInfo()
            var outSampleRate = SAMPLE_RATE
            var outChannels = CHANNELS
            var outFloat = false
            val deadline = System.currentTimeMillis() + 120_000
            while (!outputEos && System.currentTimeMillis() < deadline) {
                if (isCancelled?.invoke() == true) throw ExportCancelledException()
                if (!inputEos) {
                    val inIdx = decoder.dequeueInputBuffer(10_000)
                    if (inIdx >= 0) {
                        val inBuf = decoder.getInputBuffer(inIdx)
                        if (inBuf == null) {
                            decoder.queueInputBuffer(inIdx, 0, 0, 0, 0)
                        } else {
                            val n = extractor.readSampleData(inBuf, 0)
                            if (n < 0) {
                                decoder.queueInputBuffer(
                                    inIdx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                                )
                                inputEos = true
                            } else {
                                decoder.queueInputBuffer(inIdx, 0, n, extractor.sampleTime, 0)
                                extractor.advance()
                            }
                        }
                    }
                }
                val outIdx = decoder.dequeueOutputBuffer(info, 10_000)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val of = decoder.outputFormat
                        outSampleRate = if (of.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                            of.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        } else {
                            SAMPLE_RATE
                        }
                        outChannels = if (of.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                            of.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        } else {
                            CHANNELS
                        }
                        outFloat = of.containsKey(MediaFormat.KEY_PCM_ENCODING) &&
                            of.getInteger(MediaFormat.KEY_PCM_ENCODING) ==
                            AudioFormat.ENCODING_PCM_FLOAT
                    }
                    outIdx >= 0 -> {
                        val outBuf = decoder.getOutputBuffer(outIdx)
                        if (outBuf != null && info.size > 0) {
                            val resampled = pcmChunkTo44100(
                                outBuf, info, outSampleRate, outChannels, outFloat,
                            )
                            if (resampled != null) {
                                val ptsMs = info.presentationTimeUs / 1000.0
                                val kept = trimChunk(resampled, ptsMs, trimStartMs, trimEndMs)
                                if (kept != null) chunks.add(kept)
                            }
                        }
                        decoder.releaseOutputBuffer(outIdx, false)
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            outputEos = true
                        }
                    }
                    else -> {
                        // INFO_TRY_AGAIN_LATER: keep waiting.
                    }
                }
            }
            if (chunks.isEmpty()) return ShortArray(0)
            var total = 0
            for (c in chunks) total += c.size
            val out = ShortArray(total)
            var pos = 0
            for (c in chunks) {
                c.copyInto(out, pos)
                pos += c.size
            }
            return out
        } finally {
            try {
                decoder?.stop()
            } catch (_: Exception) {
            }
            try {
                decoder?.release()
            } catch (_: Exception) {
            }
            extractor.release()
        }
    }

    /** Converts one decoded output buffer to 44.1 kHz stereo 16-bit PCM. */
    private fun pcmChunkTo44100(
        buf: ByteBuffer,
        info: MediaCodec.BufferInfo,
        srcRate: Int,
        srcChannels: Int,
        isFloat: Boolean,
    ): ShortArray? {
        if (srcChannels <= 0 || srcRate <= 0) return null
        val bytesPerSample = if (isFloat) 4 else 2
        val sampleCount = info.size / bytesPerSample
        if (sampleCount <= 0) return null
        buf.position(info.offset)
        buf.limit(info.offset + info.size)
        buf.order(ByteOrder.LITTLE_ENDIAN)
        val floats = FloatArray(sampleCount)
        if (isFloat) {
            val fb = buf.asFloatBuffer()
            for (i in floats.indices) floats[i] = fb.get(i).coerceIn(-1f, 1f)
        } else {
            val sb = buf.asShortBuffer()
            for (i in floats.indices) floats[i] = sb.get(i) / 32768f
        }
        val srcFrames = sampleCount / srcChannels
        if (srcFrames <= 0) return null
        val outFrames = if (srcRate == SAMPLE_RATE) {
            srcFrames
        } else {
            ((srcFrames.toLong() * SAMPLE_RATE) / srcRate).toInt().coerceAtLeast(1)
        }
        val out = ShortArray(outFrames * 2)
        for (n in 0 until outFrames) {
            val srcPos = if (srcRate == SAMPLE_RATE) {
                n.toDouble()
            } else {
                n * srcRate.toDouble() / SAMPLE_RATE
            }
            val idx = srcPos.toInt().coerceIn(0, srcFrames - 1)
            val frac = (srcPos - idx).coerceIn(0.0, 1.0)
            val idx2 = min(idx + 1, srcFrames - 1)
            for (ch in 0..1) {
                val srcCh = when {
                    srcChannels == 1 -> 0
                    ch < srcChannels -> ch
                    else -> 0
                }
                val s0 = floats[idx * srcChannels + srcCh]
                val s1 = floats[idx2 * srcChannels + srcCh]
                val v = s0 + (s1 - s0) * frac.toFloat()
                out[n * 2 + ch] =
                    (v * 32767f).roundToInt().coerceIn(-32768, 32767).toShort()
            }
        }
        return out
    }

    /** Keeps the part of a 44.1 kHz stereo chunk that overlaps the trim range. */
    private fun trimChunk(
        chunk: ShortArray,
        ptsMs: Double,
        trimStartMs: Int,
        trimEndMs: Int,
    ): ShortArray? {
        val frames = chunk.size / 2
        val chunkDurMs = frames * 1000.0 / SAMPLE_RATE
        val keepFromMs = max(0.0, trimStartMs - ptsMs)
        val keepToMs = if (trimEndMs > 0) {
            min(chunkDurMs, trimEndMs - ptsMs)
        } else {
            chunkDurMs
        }
        if (keepToMs <= keepFromMs) return null
        val fromSample = (keepFromMs * SAMPLE_RATE / 1000.0).roundToInt()
            .coerceIn(0, frames)
        val toSample = (keepToMs * SAMPLE_RATE / 1000.0).roundToInt()
            .coerceIn(fromSample, frames)
        if (toSample <= fromSample) return null
        return chunk.copyOfRange(fromSample * 2, toSample * 2)
    }

    // ------------------------------------------------------------------
    // Speed / reverse
    // ------------------------------------------------------------------

    /**
     * Applies a clip's speed curve to decoded (trimmed) PCM: the output
     * sample at output time x comes from source time
     * clip.sourceOffsetAtOutputMs(x), linearly interpolated. Mirrors the
     * FFmpeg chain (trim -> setpts speed per piece -> concat).
     */
    fun applySpeedCurve(pcm: ShortArray, clip: ClipJob): ShortArray {
        val inFrames = pcm.size / 2
        if (inFrames == 0) return pcm
        val outMs = clip.outputMs - clip.freezeMs
        val outFrames = max(0, (outMs * SAMPLE_RATE / 1000.0).roundToInt())
        val out = ShortArray(outFrames * 2)
        for (n in 0 until outFrames) {
            val xMs = n * 1000.0 / SAMPLE_RATE
            val srcMs = clip.sourceOffsetAtOutputMs(xMs)
            val srcPos = srcMs * SAMPLE_RATE / 1000.0
            val idx = srcPos.toInt().coerceIn(0, inFrames - 1)
            val frac = (srcPos - idx).coerceIn(0.0, 1.0)
            val idx2 = min(idx + 1, inFrames - 1)
            for (ch in 0..1) {
                val s0 = pcm[idx * 2 + ch].toInt()
                val s1 = pcm[idx2 * 2 + ch].toInt()
                out[n * 2 + ch] =
                    (s0 + (s1 - s0) * frac).roundToInt().coerceIn(-32768, 32767).toShort()
            }
        }
        return out
    }

    /** Reverses PCM frame by frame (stereo pairs stay together). */
    fun reversePcm(pcm: ShortArray): ShortArray {
        val frames = pcm.size / 2
        val out = ShortArray(pcm.size)
        for (i in 0 until frames) {
            out[i * 2] = pcm[(frames - 1 - i) * 2]
            out[i * 2 + 1] = pcm[(frames - 1 - i) * 2 + 1]
        }
        return out
    }

    // ------------------------------------------------------------------
    // Mixing + AAC encoding
    // ------------------------------------------------------------------

    /**
     * One audio source placed on the mix timeline. Fades are measured from
     * [fadeRefStartMs] (the clip start on the timeline, like FFmpeg's afade
     * after adelay): fade-in gain = (t - refStart) / fadeIn, fade-out gain
     * ramps to 0 over the last [fadeOutMs] before [fadeRefEndMs].
     */
    data class PlacedAudio(
        val pcm: ShortArray,
        val startMs: Double,
        val volume: Double,
        val fadeInMs: Int = 0,
        val fadeOutMs: Int = 0,
        val fadeRefStartMs: Double = 0.0,
        val fadeRefEndMs: Double = 0.0,
        val loop: Boolean = false,
        val endMs: Double = Double.MAX_VALUE,
    )

    /** One encoded AAC sample, ready to write to the muxer. */
    data class EncodedSample(val ptsUs: Long, val data: ByteArray, val flags: Int)

    /**
     * Mixes [sources] (44.1 kHz stereo PCM) over [totalMs] and AAC-encodes
     * the mix at 128 kbps. Returns the encoded samples in timestamp order
     * plus the encoder's output format (for MediaMuxer.addTrack).
     * [isCancelled] is polled per mixed chunk; when it returns true the
     * mix aborts with [ExportCancelledException].
     */
    fun mixAndEncode(
        sources: List<PlacedAudio>,
        totalMs: Double,
        isCancelled: (() -> Boolean)? = null,
    ): Pair<List<EncodedSample>, MediaFormat> {
        val totalFrames = max(0, (totalMs * SAMPLE_RATE / 1000.0).roundToInt())
        val format = MediaFormat.createAudioFormat("audio/mp4a-latm", SAMPLE_RATE, CHANNELS)
        format.setInteger(MediaFormat.KEY_BIT_RATE, 128_000)
        format.setInteger(
            MediaFormat.KEY_AAC_PROFILE,
            MediaCodecInfo.CodecProfileLevel.AACObjectLC,
        )
        val encoder = MediaCodec.createEncoderByType("audio/mp4a-latm")
        encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        encoder.start()
        val samples = ArrayList<EncodedSample>()
        var outFormat: MediaFormat? = null
        val info = MediaCodec.BufferInfo()

        fun drain(): Boolean {
            var eos = false
            while (true) {
                val outIdx = encoder.dequeueOutputBuffer(info, 0)
                if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    outFormat = encoder.outputFormat
                } else if (outIdx >= 0) {
                    val outBuf = encoder.getOutputBuffer(outIdx)
                    if (outBuf != null && info.size > 0 &&
                        (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0
                    ) {
                        val bytes = ByteArray(info.size)
                        outBuf.position(info.offset)
                        outBuf.limit(info.offset + info.size)
                        outBuf.get(bytes)
                        samples.add(EncodedSample(info.presentationTimeUs, bytes, info.flags))
                    }
                    encoder.releaseOutputBuffer(outIdx, false)
                    if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) eos = true
                } else {
                    break
                }
            }
            return eos
        }

        try {
            val chunkFrames = SAMPLE_RATE // mix + feed in 1 s chunks
            val mixBuf = FloatArray(chunkFrames * 2)
            val inBuf = ShortArray(chunkFrames * 2)
            var frame = 0
            while (frame < totalFrames) {
                if (isCancelled?.invoke() == true) throw ExportCancelledException()
                val n = min(chunkFrames, totalFrames - frame)
                mixBuf.fill(0f, 0, n * 2)
                for (src in sources) {
                    if (src.pcm.isEmpty()) continue
                    val srcFrames = src.pcm.size / 2
                    val startFrame = (src.startMs * SAMPLE_RATE / 1000.0).roundToInt()
                    val endFrame = if (src.loop) {
                        min(totalFrames, (src.endMs * SAMPLE_RATE / 1000.0).roundToInt())
                    } else {
                        min(totalFrames, startFrame + srcFrames)
                    }
                    val from = max(frame, startFrame)
                    val to = min(frame + n, endFrame)
                    if (to <= from) continue
                    for (f in from until to) {
                        val tMs = f * 1000.0 / SAMPLE_RATE
                        var gain = src.volume
                        if (src.fadeInMs > 0) {
                            val p = tMs - src.fadeRefStartMs
                            if (p < src.fadeInMs) gain *= max(0.0, p / src.fadeInMs)
                        }
                        if (src.fadeOutMs > 0) {
                            val p = tMs - src.fadeRefStartMs
                            val st = src.fadeRefEndMs - src.fadeRefStartMs - src.fadeOutMs
                            if (p > st) gain *= max(0.0, 1.0 - (p - st) / src.fadeOutMs)
                        }
                        if (gain == 0.0) continue
                        val si = if (src.loop) {
                            (f - startFrame) % srcFrames
                        } else {
                            f - startFrame
                        }
                        val base = si * 2
                        val g = gain.toFloat()
                        mixBuf[(f - frame) * 2] += src.pcm[base] * g
                        mixBuf[(f - frame) * 2 + 1] += src.pcm[base + 1] * g
                    }
                }
                for (i in 0 until n * 2) {
                    inBuf[i] = mixBuf[i].roundToInt().coerceIn(-32768, 32767).toShort()
                }
                var fed = 0
                while (fed < n) {
                    val inIdx = encoder.dequeueInputBuffer(10_000)
                    if (inIdx < 0) {
                        drain()
                        continue
                    }
                    val buf = encoder.getInputBuffer(inIdx)
                    if (buf == null) {
                        encoder.queueInputBuffer(inIdx, 0, 0, 0, 0)
                        continue
                    }
                    val maxFrames = buf.capacity() / 4
                    if (maxFrames <= 0) {
                        encoder.queueInputBuffer(inIdx, 0, 0, 0, 0)
                        continue
                    }
                    val slice = min(n - fed, min(4096, maxFrames))
                    buf.clear()
                    buf.order(ByteOrder.LITTLE_ENDIAN)
                    buf.asShortBuffer().put(inBuf, fed * 2, slice * 2)
                    encoder.queueInputBuffer(
                        inIdx, 0, slice * 4,
                        (frame + fed) * 1_000_000L / SAMPLE_RATE, 0,
                    )
                    fed += slice
                    drain()
                }
                frame += n
            }
            // End of stream, then drain until the encoder finishes.
            // Retry the EOS queue: no input buffer may be free yet.
            val eosQueueDeadline = System.currentTimeMillis() + 5_000
            var eosQueued = false
            while (!eosQueued && System.currentTimeMillis() < eosQueueDeadline) {
                val inIdx = encoder.dequeueInputBuffer(10_000)
                if (inIdx >= 0) {
                    encoder.queueInputBuffer(
                        inIdx, 0, 0,
                        totalFrames * 1_000_000L / SAMPLE_RATE,
                        MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                    )
                    eosQueued = true
                }
            }
            val deadline = System.currentTimeMillis() + 10_000
            var eos = false
            while (!eos && System.currentTimeMillis() < deadline) {
                eos = drain()
                if (!eos) Thread.sleep(5)
            }
        } finally {
            try {
                encoder.stop()
            } catch (_: Exception) {
            }
            encoder.release()
        }
        return samples to (outFormat ?: format)
    }

    /**
     * Encodes raw 44.1 kHz stereo PCM to an .m4a file (used by
     * extractAudio for non-AAC sources).
     */
    fun encodePcmToAacFile(pcm: ShortArray, outPath: String): Boolean {
        if (pcm.isEmpty()) return false
        val durationMs = pcm.size / 2 * 1000.0 / SAMPLE_RATE
        val (samples, format) = mixAndEncode(
            listOf(PlacedAudio(pcm, 0.0, 1.0)),
            durationMs,
        )
        if (samples.isEmpty()) return false
        File(outPath).parentFile?.mkdirs()
        val muxer = MediaMuxer(outPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        var started = false
        try {
            val track = muxer.addTrack(format)
            muxer.start()
            started = true
            val info = MediaCodec.BufferInfo()
            for (s in samples) {
                info.set(0, s.data.size, s.ptsUs, s.flags)
                muxer.writeSampleData(track, ByteBuffer.wrap(s.data), info)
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
}
