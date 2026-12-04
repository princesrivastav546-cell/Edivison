package com.edivison.app

import android.content.Context
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Flutter plugin for the hardware video engine.
 *
 * MethodChannel "com.edivison.app/hardware_export":
 *  - preflight() -> {supported, encoder, reason}
 *  - probeMedia({path}) -> {durationMs, width, height, rotation,
 *    hasAudio, audioMime, audioSampleRate, audioChannels}
 *    (error PROBE_FAILED when the file cannot be read)
 *  - makeThumbnail({path, atMs, outPath}) -> bool
 *  - makeWaveform({path, outPath, width, height}) -> bool
 *  - extractAudio({path, outPath}) -> bool
 *  - startExport({job, outputPath}) -> {started, error}
 *  - cancelExport() -> null
 *
 * EventChannel "com.edivison.app/hardware_export/events" emits Maps:
 *  - {type:"progress", progress: 0..1, elapsedMs}
 *  - {type:"done", path}
 *  - {type:"error", message, details}
 *  - {type:"warning", message}
 *
 * Method calls run on a single background thread (never the UI thread);
 * the export itself runs on its own thread, which owns the EGL context.
 * Only one export runs at a time; a second startExport while one runs
 * returns {started:false, error:"Export already in progress"}.
 */
class HardwareExportPlugin : FlutterPlugin, MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    private lateinit var context: Context
    private lateinit var methodChannel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private val executor: ExecutorService = Executors.newSingleThreadExecutor()
    private val cancelFlag = AtomicBoolean(false)

    @Volatile
    private var exportThread: Thread? = null

    @Volatile
    private var eventSink: EventChannel.EventSink? = null
    private val sinkLock = Object()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        methodChannel = MethodChannel(binding.binaryMessenger, "com.edivison.app/hardware_export")
        methodChannel.setMethodCallHandler(this)
        eventChannel = EventChannel(
            binding.binaryMessenger,
            "com.edivison.app/hardware_export/events",
        )
        eventChannel.setStreamHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        executor.shutdown()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "cancelExport" -> {
                // Just set the flag; the running export aborts promptly,
                // releases everything, deletes the partial output and
                // sends the "Export cancelled." error event.
                cancelFlag.set(true)
                result.success(null)
            }
            else -> executor.execute {
                try {
                    when (call.method) {
                        "preflight" -> result.success(MediaProbe.preflight(context))
                        "probeMedia" -> handleProbeMedia(call, result)
                        "makeThumbnail" -> {
                            val path = call.argument<String>("path") ?: ""
                            val atMs = call.argument<Number>("atMs")?.toInt() ?: 0
                            val outPath = call.argument<String>("outPath") ?: ""
                            result.success(MediaProbe.makeThumbnail(path, atMs, outPath))
                        }
                        "makeWaveform" -> {
                            val path = call.argument<String>("path") ?: ""
                            val outPath = call.argument<String>("outPath") ?: ""
                            val width = call.argument<Number>("width")?.toInt() ?: 0
                            val height = call.argument<Number>("height")?.toInt() ?: 0
                            result.success(MediaProbe.makeWaveform(path, outPath, width, height))
                        }
                        "extractAudio" -> {
                            val path = call.argument<String>("path") ?: ""
                            val outPath = call.argument<String>("outPath") ?: ""
                            result.success(MediaProbe.extractAudio(path, outPath))
                        }
                        "startExport" -> handleStartExport(call, result)
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    try {
                        result.error("ERROR", e.message, null)
                    } catch (_: Exception) {
                    }
                }
            }
        }
    }

    private fun handleProbeMedia(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        if (path.isNullOrEmpty()) {
            result.error("PROBE_FAILED", "No path given.", null)
            return
        }
        try {
            val info = MediaProbe.probe(path)
            result.success(
                mapOf(
                    "durationMs" to info.durationMs,
                    "width" to info.width,
                    "height" to info.height,
                    "rotation" to info.rotation,
                    "hasAudio" to info.hasAudio,
                    "audioMime" to info.audioMime,
                    "audioSampleRate" to info.audioSampleRate,
                    "audioChannels" to info.audioChannels,
                ),
            )
        } catch (e: ProbeException) {
            result.error("PROBE_FAILED", e.message, null)
        }
    }

    @Suppress("UNCHECKED_CAST")
    private fun handleStartExport(call: MethodCall, result: MethodChannel.Result) {
        if (exportThread?.isAlive == true) {
            result.success(
                mapOf("started" to false, "error" to "Export already in progress"),
            )
            return
        }
        val jobMap = call.argument<Map<String, Any?>>("job")
        val outputPath = call.argument<String>("outputPath")
        if (jobMap == null || outputPath.isNullOrEmpty()) {
            result.success(
                mapOf(
                    "started" to false,
                    "error" to "Export failed to start: missing job or output path.",
                ),
            )
            return
        }
        val job = try {
            ExportJob(jobMap)
        } catch (e: Exception) {
            result.success(
                mapOf(
                    "started" to false,
                    "error" to "Export failed to start: invalid job (${e.message}).",
                ),
            )
            return
        }
        cancelFlag.set(false)
        val exporter = HardwareExporter(context, job, outputPath, cancelFlag) { event ->
            sendEvent(event)
        }
        val thread = Thread(
            {
                try {
                    exporter.run()
                } finally {
                    if (exportThread === Thread.currentThread()) exportThread = null
                }
            },
            "edivison-export",
        )
        exportThread = thread
        thread.start()
        result.success(mapOf("started" to true, "error" to null))
    }

    private fun sendEvent(event: Map<String, Any?>) {
        synchronized(sinkLock) {
            try {
                eventSink?.success(event)
            } catch (_: Exception) {
                // The Dart side stopped listening; drop the event.
            }
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        synchronized(sinkLock) {
            eventSink = events
        }
    }

    override fun onCancel(arguments: Any?) {
        synchronized(sinkLock) {
            eventSink = null
        }
    }
}
