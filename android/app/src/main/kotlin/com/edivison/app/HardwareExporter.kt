package com.edivison.app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.SurfaceTexture
import android.graphics.YuvImage
import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.opengl.Matrix
import android.os.SystemClock
import android.view.Surface
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** Thrown when an export cannot run or fails. [details] carries the stage
 * and any extra diagnostic info for the Dart-side ExportException. */
class ExportException(message: String, val details: String = "") : Exception(message)

/** Thrown (and caught) when the user cancels; reported as "Export cancelled.". */
class ExportCancelledException : Exception("Export cancelled.")

/** One decoded frame of a reversed clip, saved as a JPEG on disk. */
private data class ReverseFrame(val sourceMs: Long, val file: File)

private data class CachedTexture(val texId: Int, val width: Int, val height: Int)

/**
 * Runs one hardware export on the export thread.
 *
 * Pipeline (all on this thread):
 *  1. validate all input files exist (fail fast, naming the missing file)
 *  2. probe every clip + video overlay (coded size, rotation, audio)
 *  3. reverse pre-pass: reversed clips are decoded forward to JPEGs
 *  4. audio: every source decoded to PCM 44.1 kHz stereo, speed-mapped,
 *     reversed, faded and mixed, then AAC-encoded (buffered for the muxer)
 *  5. video: frame-driven render — for each output frame, decode the
 *     needed source frame(s) (or pick the reversed JPEG), composite the
 *     clip(s) + text + stickers + overlays in GL, and feed the encoder
 *  6. mux video + audio samples in timestamp order, verify the file.
 *
 * Progress / completion / errors go to the Dart side through [onEvent].
 * Cancellation is cooperative: [cancelFlag] is checked between frames and
 * inside the decode loops.
 */
class HardwareExporter(
    private val context: Context,
    private val job: ExportJob,
    private val outputPath: String,
    private val cancelFlag: AtomicBoolean,
    private val onEvent: (Map<String, Any?>) -> Unit,
) {
    private var startTimeMs: Long = 0
    private var stage: String = "starting"
    private var lastProgressSentMs: Long = 0

    private val reverseTempDir: File =
        File(context.cacheDir, "edivison_reverse_${System.currentTimeMillis()}")

    // Set up during run(); used by the draw helpers.
    private lateinit var renderer: GlRenderer
    private var outW: Int = 0
    private var outH: Int = 0
    private lateinit var clipInfos: List<MediaInfo>
    private var overlayInfos = HashMap<Int, MediaInfo>()
    private var reverseFrames = HashMap<Int, List<ReverseFrame>>()
    private val players = HashMap<Int, ClipPlayer>()
    private val overlayPlayers = HashMap<Int, ClipPlayer>()
    private val textTextures = HashMap<String, CachedTexture>()
    private val stickerTextures = HashMap<Int, CachedTexture>()
    private val overlayImageTextures = HashMap<Int, CachedTexture>()
    private var reverseTexId: Int = 0
    private var lastReverseFrame: ReverseFrame? = null
    private var lastReverseClip: Int = -1

    // Muxer state (fields so the drain/write helpers can share them).
    private var muxer: MediaMuxer? = null
    private var encoder: MediaCodec? = null
    private var videoTrackIndex: Int = -1
    private var audioTrackIndex: Int = -1
    private var muxerStarted: Boolean = false
    private var audioSamples: List<AudioMixer.EncodedSample> = emptyList()
    private var audioFormat: MediaFormat? = null
    private var audioSampleIndex: Int = 0
    private var lastVideoPtsUs: Long = -1
    private val pendingVideoSamples = ArrayList<AudioMixer.EncodedSample>()

    private val chromaRgb: FloatArray by lazy {
        val c = job.chromaColor
        floatArrayOf(
            ((c ushr 16) and 0xFF) / 255f,
            ((c ushr 8) and 0xFF) / 255f,
            (c and 0xFF) / 255f,
        )
    }

    private fun checkCancelled() {
        if (cancelFlag.get()) throw ExportCancelledException()
    }

    private fun sendWarning(message: String) {
        onEvent(mapOf("type" to "warning", "message" to message))
    }

    // ------------------------------------------------------------------
    // Entry point
    // ------------------------------------------------------------------

    fun run() {
        startTimeMs = SystemClock.elapsedRealtime()
        try {
            stage = "validating"
            validate()

            stage = "probing clips"
            clipInfos = job.clips.map { clip ->
                try {
                    MediaProbe.probe(clip.path)
                } catch (e: ProbeException) {
                    throw ExportException(
                        "Could not read video ${File(clip.path).name}.",
                        e.message ?: "",
                    )
                }
            }
            for ((i, ov) in job.overlays.withIndex()) {
                if (!ov.isVideo) continue
                overlayInfos[i] = try {
                    MediaProbe.probe(ov.path)
                } catch (e: ProbeException) {
                    throw ExportException(
                        "Could not read overlay video ${File(ov.path).name}.",
                        e.message ?: "",
                    )
                }
            }

            stage = "preparing reverse"
            for ((i, clip) in job.clips.withIndex()) {
                checkCancelled()
                if (clip.reverse) reverseFrames[i] = prepareReverseFrames(clip)
            }

            stage = "decoding audio"
            val audioSources = buildAudioSources()
            val samples: List<AudioMixer.EncodedSample>
            val format: MediaFormat?
            if (audioSources.isNotEmpty()) {
                stage = "mixing audio"
                val (s, f) = AudioMixer.mixAndEncode(
                    audioSources,
                    job.effectiveTotalMs,
                ) { cancelFlag.get() }
                samples = s
                format = f
            } else {
                samples = emptyList()
                format = null
            }

            stage = "rendering video"
            renderVideo(samples, format)

            stage = "finalizing"
            val outFile = File(outputPath)
            if (!outFile.exists() || outFile.length() == 0L) {
                throw ExportException("Export failed — the output file is empty.")
            }
            onEvent(mapOf("type" to "done", "path" to outputPath))
        } catch (_: ExportCancelledException) {
            cleanupPartialOutput()
            onEvent(mapOf("type" to "error", "message" to "Export cancelled.", "details" to ""))
        } catch (e: ExportException) {
            cleanupPartialOutput()
            onEvent(
                mapOf(
                    "type" to "error",
                    "message" to (e.message ?: "Export failed."),
                    "details" to "Stage: $stage\n${e.details}",
                ),
            )
        } catch (e: Exception) {
            cleanupPartialOutput()
            onEvent(
                mapOf(
                    "type" to "error",
                    "message" to "Export failed: ${e.message ?: e.javaClass.simpleName}",
                    "details" to "Stage: $stage\n${e.stackTraceToString().take(2000)}",
                ),
            )
        } finally {
            try {
                reverseTempDir.deleteRecursively()
            } catch (_: Exception) {
            }
        }
    }

    private fun cleanupPartialOutput() {
        try {
            val f = File(outputPath)
            if (f.exists()) f.delete()
        } catch (_: Exception) {
        }
    }

    // ------------------------------------------------------------------
    // Validation
    // ------------------------------------------------------------------

    private fun validate() {
        if (job.clips.isEmpty()) {
            throw ExportException("Add a video clip before exporting.")
        }
        if (job.outputWidth <= 0 || job.outputHeight <= 0) {
            throw ExportException("Invalid export size.")
        }
        val missing = ArrayList<String>()
        for (clip in job.clips) {
            if (!File(clip.path).exists()) missing.add("Video clip: ${clip.path}")
        }
        for (text in job.texts) {
            if (text.fontPath.isEmpty() || !File(text.fontPath).exists()) {
                missing.add("Font file for text \"${text.text.take(20)}\": ${text.fontPath}")
            }
        }
        for (st in job.stickers) {
            if (!File(st.imagePath).exists()) missing.add("Sticker image: ${st.imagePath}")
        }
        for (ov in job.overlays) {
            if (!File(ov.path).exists()) missing.add("Overlay: ${ov.path}")
        }
        job.music?.let {
            if (!File(it.path).exists()) missing.add("Music file: ${it.path}")
        }
        job.voiceover?.let {
            if (!File(it.path).exists()) missing.add("Voiceover file: ${it.path}")
        }
        for (t in job.audioTracks) {
            if (!File(t.path).exists()) missing.add("Audio track: ${t.path}")
        }
        if (missing.isNotEmpty()) {
            throw ExportException(
                "Some media files are missing from this device. " +
                    "Remove or re-link them and try again.",
                missing.joinToString("\n"),
            )
        }
        File(outputPath).parentFile?.mkdirs()
    }

    // ------------------------------------------------------------------
    // Reverse pre-pass
    // ------------------------------------------------------------------

    /**
     * Decodes a reversed clip's trimmed range forward (ByteBuffer mode)
     * and saves every frame as a JPEG. During the main render the frames
     * are read back in reverse order. Fails when the reversed range is
     * longer than 30 s — a full-length reverse would need hundreds of
     * megabytes of temp JPEGs on a low-end phone.
     */
    private fun prepareReverseFrames(clip: ClipJob): List<ReverseFrame> {
        val rangeMs = clip.trimmedMs
        if (rangeMs > 30_000) {
            throw ExportException(
                "Reverse is limited to 30 seconds per clip in the hardware engine.",
                "Clip \"${File(clip.path).name}\" has a ${rangeMs / 1000}s reversed range.",
            )
        }
        if (!reverseTempDir.exists()) reverseTempDir.mkdirs()
        val dir = File(reverseTempDir, "clip_${clip.path.hashCode()}")
        dir.mkdirs()
        val frames = ArrayList<ReverseFrame>()
        val extractor = MediaExtractor()
        var decoder: MediaCodec? = null
        try {
            extractor.setDataSource(clip.path)
            var videoTrack = -1
            var format: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val f = extractor.getTrackFormat(i)
                val m = f.getString(MediaFormat.KEY_MIME)
                if (m != null && m.startsWith("video/")) {
                    videoTrack = i
                    format = f
                    break
                }
            }
            if (videoTrack < 0 || format == null) {
                throw ExportException("No video track found in ${File(clip.path).name}.")
            }
            extractor.selectTrack(videoTrack)
            extractor.seekTo(clip.trimStartMs * 1000L, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            val mime = format.getString(MediaFormat.KEY_MIME)
                ?: throw ExportException("No video track found in ${File(clip.path).name}.")
            decoder = MediaCodec.createDecoderByType(mime)
            decoder.configure(format, null, null, 0)
            decoder.start()
            val info = MediaCodec.BufferInfo()
            var inputEos = false
            var outputEos = false
            var index = 0
            val deadline = System.currentTimeMillis() + 120_000
            while (!outputEos && System.currentTimeMillis() < deadline) {
                checkCancelled()
                if (!inputEos) {
                    val inIdx = decoder.dequeueInputBuffer(10_000)
                    if (inIdx >= 0) {
                        val inBuf = decoder.getInputBuffer(inIdx)
                        if (inBuf == null) {
                            decoder.queueInputBuffer(inIdx, 0, 0, 0, 0)
                        } else {
                            val n = extractor.readSampleData(inBuf, 0)
                            if (n < 0 || extractor.sampleTime > clip.trimEndMs * 1000L) {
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
                    }
                    outIdx >= 0 -> {
                        val ptsUs = info.presentationTimeUs
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            decoder.releaseOutputBuffer(outIdx, false)
                            outputEos = true
                        } else if (ptsUs in (clip.trimStartMs * 1000L)..(clip.trimEndMs * 1000L)) {
                            val image = decoder.getOutputImage(outIdx)
                            if (image != null) {
                                try {
                                    val file = File(dir, "frame_%06d.jpg".format(index))
                                    if (writeJpeg(image, file)) {
                                        frames.add(ReverseFrame(ptsUs / 1000, file))
                                    }
                                    index++
                                } finally {
                                    image.close()
                                }
                            }
                            decoder.releaseOutputBuffer(outIdx, false)
                        } else {
                            decoder.releaseOutputBuffer(outIdx, false)
                        }
                    }
                    else -> {
                    }
                }
            }
            if (frames.isEmpty()) {
                throw ExportException(
                    "Could not decode video from ${File(clip.path).name} for the reverse effect.",
                )
            }
            return frames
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

    /** Converts one decoded YUV_420_888 frame to a JPEG file. */
    private fun writeJpeg(image: Image, file: File): Boolean {
        val crop = image.cropRect
        val w = crop.width()
        val h = crop.height()
        if (w <= 0 || h <= 0) return false
        val nv21 = ByteArray(w * h * 3 / 2)
        val yPlane = image.planes[0]
        val uPlane = image.planes[1]
        val vPlane = image.planes[2]
        val yBuf = yPlane.buffer
        val yRowStride = yPlane.rowStride
        for (row in 0 until h) {
            val srcPos = (crop.top + row) * yRowStride + crop.left
            val dup = yBuf.duplicate()
            dup.position(srcPos)
            dup.get(nv21, row * w, w)
        }
        val uBuf = uPlane.buffer
        val vBuf = vPlane.buffer
        val uRowStride = uPlane.rowStride
        val vRowStride = vPlane.rowStride
        val uPixStride = uPlane.pixelStride
        val vPixStride = vPlane.pixelStride
        var dst = w * h
        for (row in 0 until h / 2) {
            val uRow = (crop.top / 2 + row) * uRowStride
            val vRow = (crop.top / 2 + row) * vRowStride
            for (col in 0 until w / 2) {
                val uPos = uRow + (crop.left / 2 + col) * uPixStride
                val vPos = vRow + (crop.left / 2 + col) * vPixStride
                nv21[dst++] = vBuf.get(vPos) // NV21 interleaves V then U
                nv21[dst++] = uBuf.get(uPos)
            }
        }
        val yuv = YuvImage(nv21, ImageFormat.NV21, w, h, null)
        FileOutputStream(file).use { out ->
            if (!yuv.compressToJpeg(Rect(0, 0, w, h), 80, out)) return false
        }
        return file.exists() && file.length() > 0
    }

    /** The JPEG whose source time is the largest <= [sourceMs]. */
    private fun reverseFrameFor(frames: List<ReverseFrame>, sourceMs: Double): ReverseFrame? {
        if (frames.isEmpty()) return null
        var best: ReverseFrame? = null
        var lo = 0
        var hi = frames.size - 1
        while (lo <= hi) {
            val mid = (lo + hi) / 2
            if (frames[mid].sourceMs <= sourceMs) {
                best = frames[mid]
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best ?: frames.first()
    }

    // ------------------------------------------------------------------
    // Audio sources
    // ------------------------------------------------------------------

    private fun buildAudioSources(): List<AudioMixer.PlacedAudio> {
        val sources = ArrayList<AudioMixer.PlacedAudio>()
        for ((i, clip) in job.clips.withIndex()) {
            checkCancelled()
            if (!clipInfos[i].hasAudio) continue
            if (clip.trimmedMs <= 0) continue // zero-length trim: no audio
            val raw = decodeAudioOrFail(
                clip.path, clip.trimStartMs, clip.trimEndMs,
                "clip ${File(clip.path).name}",
            )
            if (raw.isEmpty()) continue
            var pcm = AudioMixer.applySpeedCurve(raw, clip)
            if (clip.reverse) pcm = AudioMixer.reversePcm(pcm)
            val clipStart = job.clipStarts[i]
            val fadeIn = min(clip.fadeInMs.toDouble(), clip.outputMs / 2).roundToInt()
            val fadeOut = min(clip.fadeOutMs.toDouble(), clip.outputMs / 2).roundToInt()
            sources.add(
                AudioMixer.PlacedAudio(
                    pcm = pcm,
                    startMs = clipStart + clip.freezeMs,
                    volume = if (clip.muted) 0.0 else clip.volume,
                    fadeInMs = fadeIn,
                    fadeOutMs = fadeOut,
                    fadeRefStartMs = clipStart,
                    fadeRefEndMs = clipStart + clip.outputMs,
                ),
            )
        }
        job.music?.let { music ->
            val pcm = decodeAudioOrFail(music.path, music.trimStartMs, 0, "music")
            sources.add(AudioMixer.PlacedAudio(pcm, music.offsetMs.toDouble(), music.volume))
        }
        job.voiceover?.let { vo ->
            val pcm = decodeAudioOrFail(vo.path, 0, 0, "voiceover")
            sources.add(AudioMixer.PlacedAudio(pcm, 0.0, vo.volume))
        }
        for (track in job.audioTracks) {
            val pcm = decodeAudioOrFail(
                track.path, track.trimStartMs, track.trimEndMs, "audio track",
            )
            sources.add(AudioMixer.PlacedAudio(pcm, track.startMs.toDouble(), track.volume))
        }
        for ((i, ov) in job.overlays.withIndex()) {
            if (!ov.isVideo) continue
            val info = overlayInfos[i] ?: continue
            if (!info.hasAudio) continue
            val pcm = decodeAudioOrFail(ov.path, 0, 0, "overlay video")
            // Loop the overlay audio to fill its window (FFmpeg loops the input).
            sources.add(
                AudioMixer.PlacedAudio(
                    pcm = pcm,
                    startMs = ov.startMs,
                    volume = ov.volume,
                    loop = true,
                    endMs = ov.endMs,
                ),
            )
        }
        return sources
    }

    private fun decodeAudioOrFail(
        path: String,
        trimStartMs: Int,
        trimEndMs: Int,
        what: String,
    ): ShortArray {
        val pcm = try {
            AudioMixer.decodeToPcm(path, trimStartMs, trimEndMs) { cancelFlag.get() }
        } catch (e: ExportCancelledException) {
            throw e
        } catch (e: Exception) {
            throw ExportException(
                "Could not decode the audio of the $what (${File(path).name}).",
                e.message ?: "",
            )
        } ?: throw ExportException("The $what (${File(path).name}) has no audio track.")
        if (pcm.isEmpty()) {
            throw ExportException("The $what (${File(path).name}) has no audio track.")
        }
        return pcm
    }

    // ------------------------------------------------------------------
    // Video render + mux
    // ------------------------------------------------------------------

    private fun renderVideo(
        audioSamplesIn: List<AudioMixer.EncodedSample>,
        audioFormatIn: MediaFormat?,
    ) {
        val fps = job.fps
        var w = (job.outputWidth / 2 * 2).coerceAtLeast(2)
        var h = (job.outputHeight / 2 * 2).coerceAtLeast(2)
        val totalMs = job.effectiveTotalMs
        val frameCount = max(1, (totalMs * fps / 1000.0).roundToInt())
        val bitrate = if (job.bitrateKbps > 0) job.bitrateKbps * 1000 else defaultBitrate(h)

        try {
            // Video encoder, with a 720p fallback when the hardware
            // encoder rejects the requested size (some cap at 1080p).
            var enc = createVideoEncoder(w, h, fps, bitrate)
            if (enc == null) {
                val w720 = max(2, (w * 720.0 / h / 2).roundToInt() * 2)
                enc = createVideoEncoder(w720, 720, fps, bitrate)
                if (enc == null) {
                    throw ExportException(
                        "This phone's video encoder could not start. " +
                            "Try exporting at a lower resolution.",
                    )
                }
                w = w720
                h = 720
                sendWarning(
                    "The encoder could not handle ${job.outputWidth}x${job.outputHeight}, " +
                        "so this export is 720p.",
                )
            }
            encoder = enc
            outW = w
            outH = h
            val inputSurface = enc.createInputSurface()
            enc.start()
            renderer = GlRenderer()
            renderer.init(inputSurface, outW, outH)
            reverseTexId = renderer.createTexture2d()

            muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            audioSamples = audioSamplesIn
            audioFormat = audioFormatIn

            // Preload text / sticker / image-overlay textures so a bad
            // font or image fails fast, before any frame is rendered.
            for (text in job.texts) getTextTexture(text)
            for ((i, st) in job.stickers.withIndex()) getStickerTexture(i, st)
            for ((i, ov) in job.overlays.withIndex()) {
                if (!ov.isVideo) getOverlayImageTexture(i, ov)
            }

            for (k in 0 until frameCount) {
                checkCancelled()
                val tMs = k * 1000.0 / fps
                drawFrame(tMs)
                renderer.present(k * 1_000_000_000L / fps)
                drainEncoder(endOfStream = false)
                val now = SystemClock.elapsedRealtime()
                if (now - lastProgressSentMs >= 100) {
                    lastProgressSentMs = now
                    onEvent(
                        mapOf(
                            "type" to "progress",
                            "progress" to (tMs / totalMs).coerceIn(0.0, 1.0),
                            "elapsedMs" to (now - startTimeMs),
                        ),
                    )
                }
                releaseFinishedPlayers(tMs)
            }
            enc.signalEndOfInputStream()
            var eos = false
            val eosDeadline = System.currentTimeMillis() + 15_000
            while (!eos && System.currentTimeMillis() < eosDeadline) {
                eos = drainEncoder(endOfStream = true)
            }
            if (!eos) {
                throw ExportException("The video encoder did not finish. Try exporting again.")
            }
            flushRemainingAudio()
            if (!muxerStarted) {
                throw ExportException("The video encoder produced no frames.")
            }
        } finally {
            val playerTexIds =
                players.values.map { it.texId } + overlayPlayers.values.map { it.texId }
            for (player in players.values) {
                try {
                    player.release()
                } catch (_: Exception) {
                }
            }
            players.clear()
            for (player in overlayPlayers.values) {
                try {
                    player.release()
                } catch (_: Exception) {
                }
            }
            overlayPlayers.clear()
            try {
                if (::renderer.isInitialized) {
                    for (texId in playerTexIds) renderer.deleteTexture(texId)
                    for (tex in textTextures.values) renderer.deleteTexture(tex.texId)
                    for (tex in stickerTextures.values) renderer.deleteTexture(tex.texId)
                    for (tex in overlayImageTextures.values) renderer.deleteTexture(tex.texId)
                    if (reverseTexId != 0) renderer.deleteTexture(reverseTexId)
                }
            } catch (_: Exception) {
            }
            textTextures.clear()
            stickerTextures.clear()
            overlayImageTextures.clear()
            try {
                if (::renderer.isInitialized) renderer.release()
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
            muxer = null
            encoder = null
            muxerStarted = false
        }
    }

    private fun defaultBitrate(height: Int): Int = when {
        height >= 2160 -> 16_000_000
        height >= 1080 -> 8_000_000
        else -> 5_000_000
    }

    private fun createVideoEncoder(w: Int, h: Int, fps: Int, bitrate: Int): MediaCodec? {
        return try {
            val format = MediaFormat.createVideoFormat("video/avc", w, h)
            format.setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
            )
            format.setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            format.setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            format.setInteger(
                MediaFormat.KEY_BITRATE_MODE,
                MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR,
            )
            val enc = MediaCodec.createEncoderByType("video/avc")
            enc.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            enc
        } catch (_: Exception) {
            null
        }
    }

    /** Drains the video encoder; returns true when its EOS was seen. */
    private fun drainEncoder(endOfStream: Boolean): Boolean {
        val enc = encoder ?: return false
        var eos = false
        val info = MediaCodec.BufferInfo()
        while (true) {
            val idx = enc.dequeueOutputBuffer(info, if (endOfStream) 10_000 else 0)
            when {
                idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    if (videoTrackIndex < 0) {
                        val m = muxer ?: return false
                        videoTrackIndex = m.addTrack(enc.outputFormat)
                        // Local copy: audioFormat is a mutable property,
                        // so it cannot be smart-cast after the null check.
                        val af = audioFormat
                        if (af != null && audioTrackIndex < 0) {
                            audioTrackIndex = m.addTrack(af)
                        }
                        m.start()
                        muxerStarted = true
                        val pending = pendingVideoSamples.toList()
                        pendingVideoSamples.clear()
                        for (s in pending) writeVideoSample(s)
                    }
                }
                idx >= 0 -> {
                    val buf = enc.getOutputBuffer(idx)
                    if (buf != null && info.size > 0 &&
                        (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0
                    ) {
                        val bytes = ByteArray(info.size)
                        buf.position(info.offset)
                        buf.limit(info.offset + info.size)
                        buf.get(bytes)
                        writeVideoSample(
                            AudioMixer.EncodedSample(info.presentationTimeUs, bytes, info.flags),
                        )
                    }
                    enc.releaseOutputBuffer(idx, false)
                    if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) eos = true
                }
                else -> break
            }
            if (eos) break
        }
        return eos
    }

    private fun writeVideoSample(sample: AudioMixer.EncodedSample) {
        if (!muxerStarted) {
            pendingVideoSamples.add(sample)
            return
        }
        // Flush any audio samples that belong before this video frame, so
        // the muxer sees monotonically increasing timestamps across tracks.
        while (audioSampleIndex < audioSamples.size &&
            audioSamples[audioSampleIndex].ptsUs <= sample.ptsUs
        ) {
            writeAudioSample(audioSamples[audioSampleIndex])
            audioSampleIndex++
        }
        val m = muxer ?: return
        // Hardware encoders almost never reorder frames, but guard the
        // muxer's monotonic-timestamp requirement anyway.
        val pts = max(sample.ptsUs, lastVideoPtsUs + 1)
        val info = MediaCodec.BufferInfo()
        info.set(0, sample.data.size, pts, sample.flags)
        m.writeSampleData(videoTrackIndex, ByteBuffer.wrap(sample.data), info)
        lastVideoPtsUs = pts
    }

    private fun writeAudioSample(sample: AudioMixer.EncodedSample) {
        val m = muxer ?: return
        if (audioTrackIndex < 0) return
        val info = MediaCodec.BufferInfo()
        info.set(0, sample.data.size, sample.ptsUs, sample.flags)
        m.writeSampleData(audioTrackIndex, ByteBuffer.wrap(sample.data), info)
    }

    private fun flushRemainingAudio() {
        if (!muxerStarted) return
        while (audioSampleIndex < audioSamples.size) {
            writeAudioSample(audioSamples[audioSampleIndex])
            audioSampleIndex++
        }
    }

    // ------------------------------------------------------------------
    // Frame compositing
    // ------------------------------------------------------------------

    private fun drawFrame(tMs: Double) {
        renderer.clearBlack()
        val overlap = job.overlapMs
        var activeIdx = -1
        for (i in job.clips.indices) {
            val start = job.clipStarts[i]
            if (tMs >= start && tMs < start + job.clips[i].outputMs) {
                activeIdx = i
                break
            }
        }
        if (activeIdx < 0) activeIdx = job.clips.size - 1
        val clip = job.clips[activeIdx]
        val clipStart = job.clipStarts[activeIdx]
        val outMs = (tMs - clipStart).coerceIn(0.0, clip.outputMs)
        val inTransition = overlap > 0 && job.transitionType != "none" &&
            activeIdx < job.clips.size - 1 &&
            tMs >= clipStart + clip.outputMs - overlap
        val mix = if (inTransition) {
            ((tMs - (clipStart + clip.outputMs - overlap)) / overlap).coerceIn(0.0, 1.0)
        } else {
            0.0
        }
        if (inTransition && job.transitionType == "slideLeft") {
            // slideLeft: A slides out to the left while B slides in
            // from the right (FFmpeg slideleft).
            drawClip(activeIdx, outMs, clipDrawOpts(activeIdx).copy(offsetX = (-mix * 2).toFloat()))
            val next = job.clips[activeIdx + 1]
            val nextOutMs = (tMs - job.clipStarts[activeIdx + 1]).coerceIn(0.0, next.outputMs)
            drawClip(
                activeIdx + 1, nextOutMs,
                clipDrawOpts(activeIdx + 1).copy(
                    transition = 2,
                    mix = mix.toFloat(),
                    offsetX = ((1 - mix) * 2).toFloat(),
                ),
            )
        } else {
            drawClip(activeIdx, outMs, clipDrawOpts(activeIdx))
            if (inTransition) {
                val next = job.clips[activeIdx + 1]
                val nextOutMs =
                    (tMs - job.clipStarts[activeIdx + 1]).coerceIn(0.0, next.outputMs)
                val opts = when (job.transitionType) {
                    "wipeLeft" -> clipDrawOpts(activeIdx + 1).copy(transition = 1, mix = mix.toFloat())
                    "circleOpen" -> clipDrawOpts(activeIdx + 1).copy(transition = 4, mix = mix.toFloat())
                    else -> clipDrawOpts(activeIdx + 1).copy(alpha = mix.toFloat()) // fade/dissolve
                }
                drawClip(activeIdx + 1, nextOutMs, opts)
            }
        }
        for (text in job.texts) {
            if (tMs < text.startMs || tMs >= text.endMs) continue
            drawText(text, tMs)
        }
        for ((i, st) in job.stickers.withIndex()) {
            if (tMs < st.startMs || tMs >= st.endMs) continue
            drawSticker(i, st, tMs)
        }
        for ((i, ov) in job.overlays.withIndex()) {
            if (tMs < ov.startMs || tMs >= ov.endMs) continue
            if (ov.isVideo) drawVideoOverlay(i, ov, tMs) else drawImageOverlay(i, ov)
        }
    }

    private fun clipDrawOpts(index: Int): VideoDrawOpts {
        val clip = job.clips[index]
        return VideoDrawOpts(
            colorMatrix = clip.colorMatrix,
            colorOffset = clip.colorOffset,
            chromaEnabled = clip.chromaKey,
            chromaColorRgb = chromaRgb,
            chromaSimilarity = job.chromaSimilarity.toFloat(),
            chromaBlend = job.chromaBlend.toFloat(),
        )
    }

    private fun drawClip(index: Int, outMs: Double, opts: VideoDrawOpts) {
        val clip = job.clips[index]
        val info = clipInfos[index]
        val totalRot = (info.rotation + job.rotation) % 360
        val swapped = totalRot == 90 || totalRot == 270
        val effAspect = if (swapped) {
            info.height.toFloat() / max(1, info.width)
        } else {
            info.width.toFloat() / max(1, info.height)
        }
        val quad = Quad.letterbox(outW, outH, effAspect)
        val rMatrix = GlMatrix.sampleMatrix(info.rotation, job.rotation, job.flipH, job.flipV)
        if (clip.reverse) {
            val frames = reverseFrames[index] ?: return
            val segLen = clip.outputMs - clip.freezeMs
            val x = (outMs - clip.freezeMs).coerceIn(0.0, segLen)
            // The reversed segment at time x shows the forward frame at
            // segment time (segLen - x).
            val revSrcOffset = clip.sourceOffsetAtOutputMs(segLen - x)
            val absSrcMs = clip.trimStartMs + revSrcOffset
            val frame = reverseFrameFor(frames, absSrcMs) ?: return
            if (frame !== lastReverseFrame || index != lastReverseClip) {
                val bmp = BitmapFactory.decodeFile(frame.file.absolutePath)
                if (bmp != null) {
                    try {
                        renderer.updateTexture(reverseTexId, bmp)
                    } finally {
                        bmp.recycle()
                    }
                    lastReverseFrame = frame
                    lastReverseClip = index
                }
            }
            val texMatrix = GlMatrix.multiply(GlMatrix.FLIP_V, rMatrix)
            renderer.drawImage(reverseTexId, texMatrix, quad, opts)
        } else {
            val player = players.getOrPut(index) {
                ClipPlayer(clip.path, clip.trimStartMs, info.width, info.height)
                    .also { it.open(renderer) }
            }
            val targetUs = ((clip.trimStartMs + clip.sourceMsAtOutput(outMs)) * 1000).toLong()
            val ok = player.advanceTo(targetUs)
            if (!ok && player.currentPtsUs < 0) {
                throw ExportException(
                    "Could not decode video from ${File(clip.path).name}. " +
                        "The file may be damaged or in an unsupported format.",
                )
            }
            if (player.currentPtsUs < 0) return // no frame yet; leave black
            val texMatrix = GlMatrix.multiply(player.stMatrix, rMatrix)
            renderer.drawVideo(player.texId, texMatrix, quad, opts)
        }
    }

    private fun drawText(text: TextJob, tMs: Double) {
        val uSec = (tMs - text.startMs) / 1000.0
        var x = evalKeyframes(keyframePoints(text.keyframes) { it.x }, text.x, uSec)
        var y = evalKeyframes(keyframePoints(text.keyframes) { it.y }, text.y, uSec)
        var scale = evalKeyframes(keyframePoints(text.keyframes) { it.scale }, 1.0, uSec)
        var opacity = evalKeyframes(keyframePoints(text.keyframes) { it.opacity }, 1.0, uSec)
        when (text.animation) {
            "slideLeft" -> if (uSec < 0.5) x += 0.2 * (1 - uSec / 0.5)
            "slideUp" -> if (uSec < 0.5) y += 0.15 * (1 - uSec / 0.5)
            "pop" -> if (uSec < 0.3) scale *= 0.6 + 0.4 * uSec / 0.3
            "fade", "typewriter" -> if (uSec < 0.5) opacity *= uSec / 0.5
        }
        val tex = getTextTexture(text)
        val wPx = tex.width * scale.toFloat()
        val hPx = tex.height * scale.toFloat()
        val quad = Quad.fromPixels(
            outW, outH, (x * outW).toFloat(), (y * outH).toFloat(), wPx, hPx,
        )
        renderer.drawImage(
            tex.texId, GlMatrix.IDENTITY, quad,
            VideoDrawOpts(alpha = opacity.toFloat().coerceIn(0f, 1f)),
        )
    }

    private fun drawSticker(index: Int, st: StickerJob, tMs: Double) {
        val uSec = (tMs - st.startMs) / 1000.0
        val x = evalKeyframes(keyframePoints(st.keyframes) { it.x }, st.x, uSec)
        val y = evalKeyframes(keyframePoints(st.keyframes) { it.y }, st.y, uSec)
        // Scale/opacity use the FIRST keyframe value (v1.2 behaviour).
        val firstScale = st.keyframes.firstOrNull { it.scale != null }?.scale ?: 1.0
        val firstOpacity = st.keyframes.firstOrNull { it.opacity != null }?.opacity ?: 1.0
        val tex = getStickerTexture(index, st)
        val wPx = (st.size * firstScale).toFloat()
        val hPx = wPx * tex.height / tex.width
        val quad = Quad.fromPixels(
            outW, outH, (x * outW).toFloat(), (y * outH).toFloat(), wPx, hPx,
        )
        renderer.drawImage(
            tex.texId, GlMatrix.IDENTITY, quad,
            VideoDrawOpts(alpha = firstOpacity.toFloat().coerceIn(0f, 1f)),
        )
    }

    private fun drawImageOverlay(index: Int, ov: OverlayJob) {
        val tex = getOverlayImageTexture(index, ov)
        val wPx = (ov.widthFrac * outW).toFloat()
        val hPx = wPx * tex.height / tex.width
        val quad = Quad.fromPixels(
            outW, outH, (ov.x * outW).toFloat(), (ov.y * outH).toFloat(), wPx, hPx,
        )
        renderer.drawImage(tex.texId, GlMatrix.IDENTITY, quad, VideoDrawOpts(alpha = 1f))
    }

    private fun drawVideoOverlay(index: Int, ov: OverlayJob, tMs: Double) {
        val info = overlayInfos[index] ?: return
        val durMs = info.durationMs
        val srcMs = if (durMs > 0) (tMs - ov.startMs) % durMs else 0.0
        val player = overlayPlayers.getOrPut(index) {
            ClipPlayer(ov.path, 0, info.width, info.height, loop = true)
                .also { it.open(renderer) }
        }
        val ok = player.advanceTo((srcMs * 1000).toLong())
        if (!ok && player.currentPtsUs < 0) {
            throw ExportException(
                "Could not decode the overlay video ${File(ov.path).name}. " +
                    "The file may be damaged or in an unsupported format.",
            )
        }
        if (player.currentPtsUs < 0) return
        val swapped = info.rotation == 90 || info.rotation == 270
        val effAspect = if (swapped) {
            info.height.toFloat() / max(1, info.width)
        } else {
            info.width.toFloat() / max(1, info.height)
        }
        val wPx = (ov.widthFrac * outW).toFloat()
        val hPx = wPx / effAspect
        val quad = Quad.fromPixels(
            outW, outH, (ov.x * outW).toFloat(), (ov.y * outH).toFloat(), wPx, hPx,
        )
        // Overlay videos get their own rotation metadata, but NOT the
        // project rotation/flip (FFmpeg applies those per main clip only).
        val rMatrix = GlMatrix.sampleMatrix(info.rotation, 0, false, false)
        val texMatrix = GlMatrix.multiply(player.stMatrix, rMatrix)
        renderer.drawVideo(player.texId, texMatrix, quad, VideoDrawOpts())
    }

    private fun releaseFinishedPlayers(tMs: Double) {
        val doneClips = ArrayList<Int>()
        for ((index, _) in players) {
            val end = job.clipStarts[index] + job.clips[index].outputMs
            if (tMs >= end) doneClips.add(index)
        }
        for (index in doneClips) {
            val player = players.remove(index) ?: continue
            val texId = player.texId
            try {
                player.release()
            } catch (_: Exception) {
            }
            try {
                renderer.deleteTexture(texId)
            } catch (_: Exception) {
            }
        }
        val doneOverlays = ArrayList<Int>()
        for ((index, _) in overlayPlayers) {
            if (tMs >= job.overlays[index].endMs) doneOverlays.add(index)
        }
        for (index in doneOverlays) {
            val player = overlayPlayers.remove(index) ?: continue
            val texId = player.texId
            try {
                player.release()
            } catch (_: Exception) {
            }
            try {
                renderer.deleteTexture(texId)
            } catch (_: Exception) {
            }
        }
    }

    // ------------------------------------------------------------------
    // Texture caches (loaded once per export; deleted in renderVideo's
    // finally block)
    // ------------------------------------------------------------------

    private fun getTextTexture(text: TextJob): CachedTexture {
        val key = "${text.text}|${text.fontPath}|${text.fontSize}|${text.color}"
        return textTextures.getOrPut(key) {
            val bmp = renderer.createTextBitmap(
                text.text, text.fontPath, text.fontSize.toFloat(), text.color,
            ) ?: throw ExportException(
                "Could not render the text \"${text.text.take(30)}\" — " +
                    "the font file could not be loaded.",
            )
            try {
                CachedTexture(renderer.loadTexture(bmp), bmp.width, bmp.height)
            } finally {
                bmp.recycle()
            }
        }
    }

    private fun getStickerTexture(index: Int, st: StickerJob): CachedTexture {
        return stickerTextures.getOrPut(index) {
            val bmp = BitmapFactory.decodeFile(st.imagePath)
                ?: throw ExportException(
                    "Could not load the sticker image ${File(st.imagePath).name}.",
                )
            try {
                CachedTexture(renderer.loadTexture(bmp), bmp.width, bmp.height)
            } finally {
                bmp.recycle()
            }
        }
    }

    private fun getOverlayImageTexture(index: Int, ov: OverlayJob): CachedTexture {
        return overlayImageTextures.getOrPut(index) {
            val bmp = BitmapFactory.decodeFile(ov.path)
                ?: throw ExportException(
                    "Could not load the overlay image ${File(ov.path).name}.",
                )
            try {
                CachedTexture(renderer.loadTexture(bmp), bmp.width, bmp.height)
            } finally {
                bmp.recycle()
            }
        }
    }

    // ------------------------------------------------------------------
    // ClipPlayer: one video file decoded to a SurfaceTexture.
    // Frame-driven: advanceTo(targetUs) decodes until the texture holds
    // the frame for targetUs (the latest frame with pts <= target, or the
    // first frame when the file's timestamps start after 0). A decoded
    // frame whose pts is past the target is held in [pendingIndex] and
    // rendered on a later call — it is never dropped.
    // ------------------------------------------------------------------

    private inner class ClipPlayer(
        val path: String,
        val trimStartMs: Int,
        val width: Int,
        val height: Int,
        val loop: Boolean = false,
    ) {
        private var extractor: MediaExtractor? = null
        private var decoder: MediaCodec? = null
        private var surfaceTexture: SurfaceTexture? = null
        private var surface: Surface? = null
        var texId: Int = 0
        val stMatrix: FloatArray = FloatArray(16).apply { Matrix.setIdentityM(this, 0) }
        var currentPtsUs: Long = -1
        private var pendingIndex: Int = -1
        private var pendingPtsUs: Long = 0
        private var inputEos: Boolean = false
        private var outputEos: Boolean = false
        private var frameAvailable: Boolean = false
        private val frameLock = Object()

        fun open(renderer: GlRenderer) {
            texId = renderer.createOesTexture()
            val st = renderer.createSurfaceTexture(texId, width, height)
            st.setOnFrameAvailableListener {
                synchronized(frameLock) {
                    frameAvailable = true
                    frameLock.notifyAll()
                }
            }
            surfaceTexture = st
            surface = Surface(st)
            val ext = MediaExtractor()
            try {
                ext.setDataSource(path)
            } catch (e: Exception) {
                ext.release()
                throw ExportException("Could not read video ${File(path).name}.", e.message ?: "")
            }
            var videoTrack = -1
            var format: MediaFormat? = null
            for (i in 0 until ext.trackCount) {
                val f = ext.getTrackFormat(i)
                val mime = f.getString(MediaFormat.KEY_MIME)
                if (mime != null && mime.startsWith("video/")) {
                    videoTrack = i
                    format = f
                    break
                }
            }
            if (videoTrack < 0 || format == null) {
                ext.release()
                throw ExportException("No video track found in ${File(path).name}.")
            }
            extractor = ext
            ext.selectTrack(videoTrack)
            ext.seekTo(trimStartMs * 1000L, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            val mime = format.getString(MediaFormat.KEY_MIME)
                ?: throw ExportException("No video track found in ${File(path).name}.")
            val dec = MediaCodec.createDecoderByType(mime)
            dec.configure(format, surface, null, 0)
            dec.start()
            decoder = dec
        }

        fun advanceTo(targetUs: Long): Boolean {
            val dec = decoder ?: return false
            var lastProgressAt = System.currentTimeMillis()
            val info = MediaCodec.BufferInfo()
            while (true) {
                checkCancelled()
                if (pendingIndex >= 0) {
                    if (pendingPtsUs <= targetUs || currentPtsUs < 0) {
                        val pts = pendingPtsUs
                        val idx = pendingIndex
                        pendingIndex = -1
                        renderReleasedFrame(dec, idx, pts)
                        lastProgressAt = System.currentTimeMillis()
                        continue
                    }
                    return currentPtsUs >= 0
                }
                if (outputEos) return currentPtsUs >= 0
                val idx = dec.dequeueOutputBuffer(info, 10_000)
                when {
                    idx == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                        feedInput()
                        if (System.currentTimeMillis() - lastProgressAt > 10_000) {
                            return currentPtsUs >= 0
                        }
                    }
                    idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        lastProgressAt = System.currentTimeMillis()
                    }
                    idx < 0 -> {
                    }
                    else -> {
                        lastProgressAt = System.currentTimeMillis()
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            dec.releaseOutputBuffer(idx, false)
                            outputEos = true
                            if (loop) {
                                restartLoop()
                                continue
                            }
                            return currentPtsUs >= 0
                        }
                        val pts = info.presentationTimeUs
                        if (pts < trimStartMs * 1000L) {
                            dec.releaseOutputBuffer(idx, false)
                            continue
                        }
                        if (pts <= targetUs || currentPtsUs < 0) {
                            renderReleasedFrame(dec, idx, pts)
                        } else {
                            pendingIndex = idx
                            pendingPtsUs = pts
                            return currentPtsUs >= 0
                        }
                    }
                }
            }
        }

        private fun renderReleasedFrame(dec: MediaCodec, idx: Int, pts: Long) {
            dec.releaseOutputBuffer(idx, true)
            awaitFrame(2500)
            try {
                surfaceTexture?.updateTexImage()
                surfaceTexture?.getTransformMatrix(stMatrix)
            } catch (_: Exception) {
                // No frame was ready yet; the next update picks it up.
            }
            currentPtsUs = pts
        }

        private fun awaitFrame(timeoutMs: Long): Boolean {
            synchronized(frameLock) {
                val deadline = System.currentTimeMillis() + timeoutMs
                while (!frameAvailable) {
                    val remaining = deadline - System.currentTimeMillis()
                    if (remaining <= 0) return false
                    try {
                        frameLock.wait(remaining)
                    } catch (_: InterruptedException) {
                        return false
                    }
                }
                frameAvailable = false
                return true
            }
        }

        private fun feedInput() {
            if (inputEos) return
            val dec = decoder ?: return
            val ext = extractor ?: return
            val idx = dec.dequeueInputBuffer(0)
            if (idx < 0) return
            val buf = dec.getInputBuffer(idx)
            if (buf == null) {
                dec.queueInputBuffer(idx, 0, 0, 0, 0)
                return
            }
            val n = ext.readSampleData(buf, 0)
            if (n < 0) {
                dec.queueInputBuffer(idx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                inputEos = true
            } else {
                dec.queueInputBuffer(idx, 0, n, ext.sampleTime, 0)
                ext.advance()
            }
        }

        private fun restartLoop() {
            val dec = decoder ?: return
            val ext = extractor ?: return
            if (pendingIndex >= 0) {
                try {
                    dec.releaseOutputBuffer(pendingIndex, false)
                } catch (_: Exception) {
                }
                pendingIndex = -1
            }
            dec.flush()
            ext.seekTo(0, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            inputEos = false
            outputEos = false
        }

        fun release() {
            try {
                decoder?.stop()
            } catch (_: Exception) {
            }
            try {
                decoder?.release()
            } catch (_: Exception) {
            }
            try {
                extractor?.release()
            } catch (_: Exception) {
            }
            try {
                surface?.release()
            } catch (_: Exception) {
            }
            try {
                surfaceTexture?.release()
            } catch (_: Exception) {
            }
            decoder = null
            extractor = null
            surface = null
            surfaceTexture = null
        }
    }
}
