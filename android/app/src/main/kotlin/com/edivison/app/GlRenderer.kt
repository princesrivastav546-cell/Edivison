package com.edivison.app

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.SurfaceTexture
import android.graphics.Typeface
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLSurface
import android.opengl.EGLExt
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.opengl.GLUtils
import android.opengl.Matrix
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import kotlin.math.max

/**
 * A quad in NDC coordinates: centre (cx, cy), half extents (hw, hh).
 * cy is up (GL convention).
 */
data class Quad(val cx: Float, val cy: Float, val hw: Float, val hh: Float) {
    companion object {
        /** Pixel rect -> NDC quad. (centerXPx, centerYPx) is the centre in
         * pixels measured from the top-left of the frame. */
        fun fromPixels(
            canvasW: Int,
            canvasH: Int,
            centerXPx: Float,
            centerYPx: Float,
            wPx: Float,
            hPx: Float,
        ): Quad = Quad(
            (centerXPx / canvasW) * 2f - 1f,
            1f - (centerYPx / canvasH) * 2f,
            wPx / canvasW,
            hPx / canvasH,
        )

        /** Letterboxed quad for a source of aspect [srcAspect] (w/h) on a
         * [canvasW]x[canvasH] canvas: scale to fit, centred. */
        fun letterbox(canvasW: Int, canvasH: Int, srcAspect: Float): Quad {
            val canvasAspect = canvasW.toFloat() / canvasH
            return if (srcAspect > canvasAspect) {
                Quad(0f, 0f, 1f, canvasAspect / srcAspect)
            } else {
                Quad(0f, 0f, srcAspect / canvasAspect, 1f)
            }
        }
    }
}

/**
 * 4x4 matrices for the texture (UV) space.
 *
 * UV convention everywhere in this file is "v-up" (the Grafika
 * convention): vertex UV (0,0) is the BOTTOM-left of the displayed
 * image, (0,1) the TOP-left. That is the space the SurfaceTexture
 * transform matrix expects, so rotation matrices are built in it and
 * composed as texMatrix = stMatrix * R.
 *
 * Bitmaps uploaded with GLUtils.texImage2D are stored the other way
 * round (top row at v=0), so 2D textures need one extra vertical flip:
 * texMatrix = FLIP_V * R. That flip is a storage correction, not a
 * display flip — it composes correctly with the project's own flipV.
 *
 * Rotations are clockwise as seen on screen (FFmpeg transpose=1 is
 * 90 degrees clockwise).
 */
object GlMatrix {
    val IDENTITY: FloatArray
        get() = FloatArray(16).apply { Matrix.setIdentityM(this, 0) }

    val FLIP_H: FloatArray =
        floatArrayOf(-1f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 1f, 0f, 1f, 0f, 0f, 1f)
    val FLIP_V: FloatArray =
        floatArrayOf(1f, 0f, 0f, 0f, 0f, -1f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, 1f, 0f, 1f)

    /** Clockwise rotation of the sampled image, in v-up UV space. */
    fun rotation(degrees: Int): FloatArray {
        val q = (((degrees % 360) + 360) % 360 + 45) / 90 % 4
        return when (q) {
            1 -> // 90 CW: (u,v) -> (1-v, u)
                floatArrayOf(0f, 1f, 0f, 0f, -1f, 0f, 0f, 0f, 0f, 0f, 1f, 0f, 1f, 0f, 0f, 1f)
            2 -> // 180: (u,v) -> (1-u, 1-v)
                floatArrayOf(-1f, 0f, 0f, 0f, 0f, -1f, 0f, 0f, 0f, 0f, 1f, 0f, 1f, 1f, 0f, 1f)
            3 -> // 270 CW: (u,v) -> (v, 1-u)
                floatArrayOf(0f, -1f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, 1f, 0f, 1f)
            else -> IDENTITY
        }
    }

    fun multiply(a: FloatArray, b: FloatArray): FloatArray {
        val out = FloatArray(16)
        Matrix.multiplyMM(out, 0, a, 0, b, 0)
        return out
    }

    /**
     * Display-space rotation/flip for one frame: the clip's own rotation
     * metadata first, then the project rotation, then the project flips —
     * the FFmpeg order (autorotate, then transpose, then hflip/vflip).
     */
    fun sampleMatrix(
        clipRotation: Int,
        projectRotation: Int,
        flipH: Boolean,
        flipV: Boolean,
    ): FloatArray {
        var m = rotation(clipRotation + projectRotation)
        if (flipH) m = multiply(FLIP_H, m)
        if (flipV) m = multiply(FLIP_V, m)
        return m
    }
}

/** Draw options for a video (OES texture) quad. */
data class VideoDrawOpts(
    /** Row-major 4x4 colour matrix in 0..255 space (FilterPreset.combinedMatrix). */
    val colorMatrix: List<Double> = IDENTITY_16,
    /** RGBA offsets in 0..255 space. */
    val colorOffset: List<Double> = listOf(0.0, 0.0, 0.0, 0.0),
    val chromaEnabled: Boolean = false,
    val chromaColorRgb: FloatArray = floatArrayOf(0f, 1f, 0f),
    val chromaSimilarity: Float = 0.3f,
    val chromaBlend: Float = 0.1f,
    /** Uniform alpha (transition fade / dissolve). */
    val alpha: Float = 1f,
    /** 0 = none, 1 = wipeLeft, 2 = slideLeft, 4 = circleOpen. */
    val transition: Int = 0,
    /** Transition progress 0..1. */
    val mix: Float = 1f,
    /** Horizontal NDC offset of the quad (slideLeft). */
    val offsetX: Float = 0f,
)

/**
 * The OpenGL renderer: one EGL context on the export thread, drawing into
 * the video encoder's input surface.
 *
 * Two programs:
 *  - video: samples a GL_TEXTURE_EXTERNAL_OES texture (decoder output),
 *    applies the colour matrix + chroma key + transition mask, and outputs
 *    PREMULTIPLIED colour (rgb * alpha, alpha) so a single blend function
 *    (ONE, ONE_MINUS_SRC_ALPHA) works for every draw.
 *  - image: samples a normal 2D texture (text / sticker / overlay /
 *    reversed-clip JPEG). Bitmaps are premultiplied, so the same blend
 *    function is correct.
 */
class GlRenderer {
    companion object {
        private const val EGL_RECORDABLE_ANDROID = 0x3142

        private const val VERTEX_SHADER = """
            uniform mat4 uTexMatrix;
            uniform float uOffsetX;
            attribute vec4 aPosition;
            attribute vec2 aTexCoord;
            varying vec2 vTexCoord;
            void main() {
                gl_Position = vec4(aPosition.x + uOffsetX, aPosition.y, aPosition.z, aPosition.w);
                vTexCoord = (uTexMatrix * vec4(aTexCoord, 0.0, 1.0)).xy;
            }
        """

        private const val VIDEO_FRAGMENT_SHADER = """
            #extension GL_OES_EGL_image_external : require
            precision mediump float;
            varying vec2 vTexCoord;
            uniform samplerExternalOES sTexture;
            uniform mat4 uColorMatrix;
            uniform vec4 uColorOffset;
            uniform float uChromaEnabled;
            uniform vec3 uKeyColor;
            uniform float uSimilarity;
            uniform float uBlend;
            uniform float uAlpha;
            uniform int uTransition;
            uniform float uMix;
            uniform float uCanvasW;
            uniform float uCanvasH;
            void main() {
                vec4 tex = texture2D(sTexture, vTexCoord);
                vec4 c = uColorMatrix * vec4(tex.rgb, 1.0) + uColorOffset;
                vec3 rgb = clamp(c.rgb, 0.0, 1.0);
                float alpha = uAlpha * clamp(c.a, 0.0, 1.0);
                if (uChromaEnabled > 0.5) {
                    float d = distance(rgb, uKeyColor);
                    float lo = uSimilarity - uBlend;
                    float hi = uSimilarity + uBlend;
                    float a = (uBlend > 0.001)
                        ? clamp((d - lo) / (hi - lo), 0.0, 1.0)
                        : step(lo, d);
                    alpha *= a;
                }
                float mask = 1.0;
                if (uTransition == 1) {
                    // wipeLeft: the new clip is revealed left of the edge.
                    float fx = gl_FragCoord.x / uCanvasW;
                    mask = 1.0 - smoothstep(uMix, uMix + 0.02, fx);
                } else if (uTransition == 4) {
                    // circleOpen: radial reveal from the centre.
                    float aspect = uCanvasW / uCanvasH;
                    vec2 p = vec2((gl_FragCoord.x / uCanvasW - 0.5) * aspect,
                                  gl_FragCoord.y / uCanvasH - 0.5);
                    float maxR = length(vec2(0.5 * aspect, 0.5));
                    float r = uMix * maxR;
                    mask = 1.0 - smoothstep(r, r + 0.02, length(p));
                }
                alpha *= mask;
                gl_FragColor = vec4(rgb * alpha, alpha);
            }
        """

        private const val IMAGE_FRAGMENT_SHADER = """
            precision mediump float;
            varying vec2 vTexCoord;
            uniform sampler2D sTexture;
            uniform float uAlpha;
            uniform int uTransition;
            uniform float uMix;
            uniform float uCanvasW;
            uniform float uCanvasH;
            void main() {
                vec4 tex = texture2D(sTexture, vTexCoord);
                float mask = 1.0;
                if (uTransition == 1) {
                    float fx = gl_FragCoord.x / uCanvasW;
                    mask = 1.0 - smoothstep(uMix, uMix + 0.02, fx);
                } else if (uTransition == 4) {
                    float aspect = uCanvasW / uCanvasH;
                    vec2 p = vec2((gl_FragCoord.x / uCanvasW - 0.5) * aspect,
                                  gl_FragCoord.y / uCanvasH - 0.5);
                    float maxR = length(vec2(0.5 * aspect, 0.5));
                    float r = uMix * maxR;
                    mask = 1.0 - smoothstep(r, r + 0.02, length(p));
                }
                float a = tex.a * uAlpha * mask;
                gl_FragColor = vec4(tex.rgb * uAlpha * mask, a);
            }
        """
    }

    private var display: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var context: EGLContext = EGL14.EGL_NO_CONTEXT
    private var surface: EGLSurface = EGL14.EGL_NO_SURFACE
    private var canvasW: Int = 0
    private var canvasH: Int = 0

    private var videoProgram: Int = 0
    private var imageProgram: Int = 0
    private var videoHandles: VideoHandles? = null
    private var imageHandles: ImageHandles? = null

    private val posBuffer: FloatBuffer =
        ByteBuffer.allocateDirect(8 * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()
    private val uvBuffer: FloatBuffer =
        ByteBuffer.allocateDirect(8 * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()

    private class VideoHandles(program: Int) {
        val program = program
        val aPosition = GLES20.glGetAttribLocation(program, "aPosition")
        val aTexCoord = GLES20.glGetAttribLocation(program, "aTexCoord")
        val uTexMatrix = GLES20.glGetUniformLocation(program, "uTexMatrix")
        val uOffsetX = GLES20.glGetUniformLocation(program, "uOffsetX")
        val uColorMatrix = GLES20.glGetUniformLocation(program, "uColorMatrix")
        val uColorOffset = GLES20.glGetUniformLocation(program, "uColorOffset")
        val uChromaEnabled = GLES20.glGetUniformLocation(program, "uChromaEnabled")
        val uKeyColor = GLES20.glGetUniformLocation(program, "uKeyColor")
        val uSimilarity = GLES20.glGetUniformLocation(program, "uSimilarity")
        val uBlend = GLES20.glGetUniformLocation(program, "uBlend")
        val uAlpha = GLES20.glGetUniformLocation(program, "uAlpha")
        val uTransition = GLES20.glGetUniformLocation(program, "uTransition")
        val uMix = GLES20.glGetUniformLocation(program, "uMix")
        val uCanvasW = GLES20.glGetUniformLocation(program, "uCanvasW")
        val uCanvasH = GLES20.glGetUniformLocation(program, "uCanvasH")
        val sTexture = GLES20.glGetUniformLocation(program, "sTexture")
    }

    private class ImageHandles(program: Int) {
        val program = program
        val aPosition = GLES20.glGetAttribLocation(program, "aPosition")
        val aTexCoord = GLES20.glGetAttribLocation(program, "aTexCoord")
        val uTexMatrix = GLES20.glGetUniformLocation(program, "uTexMatrix")
        val uOffsetX = GLES20.glGetUniformLocation(program, "uOffsetX")
        val uAlpha = GLES20.glGetUniformLocation(program, "uAlpha")
        val uTransition = GLES20.glGetUniformLocation(program, "uTransition")
        val uMix = GLES20.glGetUniformLocation(program, "uMix")
        val uCanvasW = GLES20.glGetUniformLocation(program, "uCanvasW")
        val uCanvasH = GLES20.glGetUniformLocation(program, "uCanvasH")
        val sTexture = GLES20.glGetUniformLocation(program, "sTexture")
    }

    // ------------------------------------------------------------------
    // EGL lifecycle. All calls must happen on the thread that renders
    // (the export thread); the context is current on that thread only.
    // ------------------------------------------------------------------

    fun init(encoderSurface: Surface, width: Int, height: Int) {
        canvasW = width
        canvasH = height
        display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        if (display == EGL14.EGL_NO_DISPLAY) {
            throw RuntimeException("eglGetDisplay failed")
        }
        val version = IntArray(2)
        if (!EGL14.eglInitialize(display, version, 0, version, 1)) {
            throw RuntimeException("eglInitialize failed: ${EGL14.eglGetError()}")
        }
        val configAttribs = intArrayOf(
            EGL14.EGL_RED_SIZE, 8,
            EGL14.EGL_GREEN_SIZE, 8,
            EGL14.EGL_BLUE_SIZE, 8,
            EGL14.EGL_ALPHA_SIZE, 8,
            EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
            EGL_RECORDABLE_ANDROID, 1,
            EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT,
            EGL14.EGL_NONE,
        )
        val configs = arrayOfNulls<EGLConfig>(1)
        val numConfigs = IntArray(1)
        if (!EGL14.eglChooseConfig(display, configAttribs, 0, configs, 0, 1, numConfigs, 0) ||
            numConfigs[0] <= 0
        ) {
            throw RuntimeException("eglChooseConfig failed: ${EGL14.eglGetError()}")
        }
        val contextAttribs = intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE)
        context = EGL14.eglCreateContext(
            display, configs[0], EGL14.EGL_NO_CONTEXT, contextAttribs, 0,
        )
        if (context == EGL14.EGL_NO_CONTEXT) {
            throw RuntimeException("eglCreateContext failed: ${EGL14.eglGetError()}")
        }
        surface = EGL14.eglCreateWindowSurface(
            display, configs[0], encoderSurface, intArrayOf(EGL14.EGL_NONE), 0,
        )
        if (surface == EGL14.EGL_NO_SURFACE) {
            throw RuntimeException("eglCreateWindowSurface failed: ${EGL14.eglGetError()}")
        }
        if (!EGL14.eglMakeCurrent(display, surface, surface, context)) {
            throw RuntimeException("eglMakeCurrent failed: ${EGL14.eglGetError()}")
        }
        GLES20.glViewport(0, 0, width, height)
        GLES20.glDisable(GLES20.GL_DEPTH_TEST)
        GLES20.glDisable(GLES20.GL_CULL_FACE)
        GLES20.glEnable(GLES20.GL_BLEND)
        // Everything drawn is premultiplied (video shader premultiplies;
        // bitmaps are premultiplied), so ONE / ONE_MINUS_SRC_ALPHA is
        // correct for both programs.
        GLES20.glBlendFunc(GLES20.GL_ONE, GLES20.GL_ONE_MINUS_SRC_ALPHA)
        videoProgram = createProgram(VERTEX_SHADER, VIDEO_FRAGMENT_SHADER)
        imageProgram = createProgram(VERTEX_SHADER, IMAGE_FRAGMENT_SHADER)
        videoHandles = VideoHandles(videoProgram)
        imageHandles = ImageHandles(imageProgram)
        uvBuffer.position(0)
        uvBuffer.put(floatArrayOf(0f, 1f, 1f, 1f, 0f, 0f, 1f, 0f))
        uvBuffer.position(0)
    }

    fun release() {
        if (videoProgram != 0) GLES20.glDeleteProgram(videoProgram)
        if (imageProgram != 0) GLES20.glDeleteProgram(imageProgram)
        videoProgram = 0
        imageProgram = 0
        videoHandles = null
        imageHandles = null
        if (display != EGL14.EGL_NO_DISPLAY) {
            EGL14.eglMakeCurrent(
                display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT,
            )
            if (surface != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(display, surface)
            if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(display, context)
            EGL14.eglTerminate(display)
        }
        display = EGL14.EGL_NO_DISPLAY
        context = EGL14.EGL_NO_CONTEXT
        surface = EGL14.EGL_NO_SURFACE
    }

    fun clearBlack() {
        GLES20.glClearColor(0f, 0f, 0f, 1f)
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
    }

    /** Hands the finished frame to the encoder with its presentation time. */
    fun present(ptsNs: Long) {
        EGLExt.eglPresentationTimeANDROID(display, surface, ptsNs)
        if (!EGL14.eglSwapBuffers(display, surface)) {
            throw RuntimeException("eglSwapBuffers failed: ${EGL14.eglGetError()}")
        }
    }

    // ------------------------------------------------------------------
    // Textures
    // ------------------------------------------------------------------

    fun createOesTexture(): Int {
        val ids = IntArray(1)
        GLES20.glGenTextures(1, ids, 0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, ids[0])
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR,
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR,
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S,
            GLES20.GL_CLAMP_TO_EDGE,
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T,
            GLES20.GL_CLAMP_TO_EDGE,
        )
        return ids[0]
    }

    fun createTexture2d(): Int {
        val ids = IntArray(1)
        GLES20.glGenTextures(1, ids, 0)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, ids[0])
        GLES20.glTexParameteri(
            GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR,
        )
        GLES20.glTexParameteri(
            GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR,
        )
        GLES20.glTexParameteri(
            GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE,
        )
        GLES20.glTexParameteri(
            GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE,
        )
        return ids[0]
    }

    fun createSurfaceTexture(texId: Int, width: Int, height: Int): SurfaceTexture {
        val st = SurfaceTexture(texId)
        st.setDefaultBufferSize(width, height)
        return st
    }

    fun loadTexture(bitmap: Bitmap): Int {
        val texId = createTexture2d()
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, texId)
        GLUtils.texImage2D(GLES20.GL_TEXTURE_2D, 0, bitmap, 0)
        return texId
    }

    fun updateTexture(texId: Int, bitmap: Bitmap) {
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, texId)
        GLUtils.texImage2D(GLES20.GL_TEXTURE_2D, 0, bitmap, 0)
    }

    fun deleteTexture(texId: Int) {
        if (texId != 0) GLES20.glDeleteTextures(1, intArrayOf(texId), 0)
    }

    // ------------------------------------------------------------------
    // Drawing
    // ------------------------------------------------------------------

    fun drawVideo(texId: Int, texMatrix: FloatArray, quad: Quad, opts: VideoDrawOpts) {
        val h = videoHandles ?: return
        GLES20.glUseProgram(h.program)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, texId)
        GLES20.glUniform1i(h.sTexture, 0)
        GLES20.glUniformMatrix4fv(h.uTexMatrix, 1, false, texMatrix, 0)
        GLES20.glUniform1f(h.uOffsetX, opts.offsetX)
        GLES20.glUniformMatrix4fv(h.uColorMatrix, 1, false, toGlMatrix(opts.colorMatrix), 0)
        GLES20.glUniform4f(
            h.uColorOffset,
            opts.colorOffset.getOrElse(0) { 0.0 }.toFloat() / 255f,
            opts.colorOffset.getOrElse(1) { 0.0 }.toFloat() / 255f,
            opts.colorOffset.getOrElse(2) { 0.0 }.toFloat() / 255f,
            opts.colorOffset.getOrElse(3) { 0.0 }.toFloat() / 255f,
        )
        GLES20.glUniform1f(h.uChromaEnabled, if (opts.chromaEnabled) 1f else 0f)
        GLES20.glUniform3f(
            h.uKeyColor,
            opts.chromaColorRgb.getOrElse(0) { 0f },
            opts.chromaColorRgb.getOrElse(1) { 1f },
            opts.chromaColorRgb.getOrElse(2) { 0f },
        )
        GLES20.glUniform1f(h.uSimilarity, opts.chromaSimilarity)
        GLES20.glUniform1f(h.uBlend, opts.chromaBlend)
        GLES20.glUniform1f(h.uAlpha, opts.alpha)
        GLES20.glUniform1i(h.uTransition, opts.transition)
        GLES20.glUniform1f(h.uMix, opts.mix)
        GLES20.glUniform1f(h.uCanvasW, canvasW.toFloat())
        GLES20.glUniform1f(h.uCanvasH, canvasH.toFloat())
        drawQuad(h.aPosition, h.aTexCoord, quad)
    }

    /**
     * Draws a 2D-texture quad (text / sticker / overlay / reversed-clip
     * JPEG). [opts] carries the uniform alpha and the transition mask /
     * slide offset, so a reversed clip can be the B clip of a transition
     * exactly like a decoded clip. The colour-matrix / chroma fields of
     * [opts] are ignored here.
     */
    fun drawImage(texId: Int, texMatrix: FloatArray, quad: Quad, opts: VideoDrawOpts) {
        val h = imageHandles ?: return
        GLES20.glUseProgram(h.program)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, texId)
        GLES20.glUniform1i(h.sTexture, 0)
        GLES20.glUniformMatrix4fv(h.uTexMatrix, 1, false, texMatrix, 0)
        GLES20.glUniform1f(h.uOffsetX, opts.offsetX)
        GLES20.glUniform1f(h.uAlpha, opts.alpha)
        GLES20.glUniform1i(h.uTransition, opts.transition)
        GLES20.glUniform1f(h.uMix, opts.mix)
        GLES20.glUniform1f(h.uCanvasW, canvasW.toFloat())
        GLES20.glUniform1f(h.uCanvasH, canvasH.toFloat())
        drawQuad(h.aPosition, h.aTexCoord, quad)
    }

    private fun drawQuad(aPosition: Int, aTexCoord: Int, quad: Quad) {
        posBuffer.position(0)
        posBuffer.put(
            floatArrayOf(
                quad.cx - quad.hw, quad.cy + quad.hh, // top-left
                quad.cx + quad.hw, quad.cy + quad.hh, // top-right
                quad.cx - quad.hw, quad.cy - quad.hh, // bottom-left
                quad.cx + quad.hw, quad.cy - quad.hh, // bottom-right
            ),
        )
        posBuffer.position(0)
        uvBuffer.position(0)
        GLES20.glEnableVertexAttribArray(aPosition)
        GLES20.glVertexAttribPointer(aPosition, 2, GLES20.GL_FLOAT, false, 0, posBuffer)
        GLES20.glEnableVertexAttribArray(aTexCoord)
        GLES20.glVertexAttribPointer(aTexCoord, 2, GLES20.GL_FLOAT, false, 0, uvBuffer)
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        GLES20.glDisableVertexAttribArray(aPosition)
        GLES20.glDisableVertexAttribArray(aTexCoord)
    }

    /** Row-major 4x4 (Dart) -> column-major float[16] for glUniformMatrix4fv. */
    private fun toGlMatrix(rowMajor: List<Double>): FloatArray {
        val out = FloatArray(16)
        for (r in 0..3) {
            for (c in 0..3) {
                out[c * 4 + r] = rowMajor.getOrElse(r * 4 + c) { if (r == c) 1.0 else 0.0 }
                    .toFloat()
            }
        }
        return out
    }

    // ------------------------------------------------------------------
    // Text rendering (Canvas -> Bitmap -> 2D texture)
    // ------------------------------------------------------------------

    /**
     * Renders one line of text to a Bitmap with a transparent background.
     * [fontSizePx] is already in export pixels (Dart scaled it). A dark
     * semi-transparent stroke is drawn under the fill, like FFmpeg
     * drawtext borderw=2 bordercolor=black@0.6. Returns null when the
     * font cannot be loaded.
     */
    fun createTextBitmap(
        text: String,
        fontPath: String,
        fontSizePx: Float,
        color: Int,
    ): Bitmap? {
        val cleanText = text.replace('\n', ' ')
        val typeface = try {
            Typeface.createFromFile(fontPath)
        } catch (_: Exception) {
            null
        } ?: return null
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            this.typeface = typeface
            textSize = fontSizePx
            this.color = color
            style = Paint.Style.FILL
        }
        val textWidth = paint.measureText(cleanText)
        val fm = paint.fontMetrics
        val textHeight = fm.descent - fm.ascent
        val pad = max(4f, fontSizePx * 0.08f)
        val w = max(2, (textWidth + pad * 2).toInt())
        val h = max(2, (textHeight + pad * 2).toInt())
        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val strokePaint = Paint(paint).apply {
            style = Paint.Style.STROKE
            strokeWidth = max(1f, fontSizePx * 0.05f)
            this.color = Color.argb((0.6f * 255).toInt(), 0, 0, 0)
            strokeJoin = Paint.Join.ROUND
        }
        val baseline = pad - fm.ascent
        canvas.drawText(cleanText, pad, baseline, strokePaint)
        canvas.drawText(cleanText, pad, baseline, paint)
        return bmp
    }

    // ------------------------------------------------------------------
    // Shader helpers
    // ------------------------------------------------------------------

    private fun loadShader(type: Int, source: String): Int {
        val shader = GLES20.glCreateShader(type)
        GLES20.glShaderSource(shader, source)
        GLES20.glCompileShader(shader)
        val status = IntArray(1)
        GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, status, 0)
        if (status[0] == 0) {
            val log = GLES20.glGetShaderInfoLog(shader)
            GLES20.glDeleteShader(shader)
            throw RuntimeException("Shader compile failed: $log")
        }
        return shader
    }

    private fun createProgram(vertexSource: String, fragmentSource: String): Int {
        val vs = loadShader(GLES20.GL_VERTEX_SHADER, vertexSource)
        val fs = loadShader(GLES20.GL_FRAGMENT_SHADER, fragmentSource)
        val program = GLES20.glCreateProgram()
        GLES20.glAttachShader(program, vs)
        GLES20.glAttachShader(program, fs)
        GLES20.glLinkProgram(program)
        val status = IntArray(1)
        GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, status, 0)
        if (status[0] == 0) {
            val log = GLES20.glGetProgramInfoLog(program)
            GLES20.glDeleteProgram(program)
            throw RuntimeException("Program link failed: $log")
        }
        return program
    }
}
