package com.rkkvishva.nothing_dialer

import android.content.Context
import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.RenderEffect
import android.graphics.RenderNode
import android.graphics.Shader
import android.os.Build
import android.view.View
import android.widget.FrameLayout
import android.widget.LinearLayout

/**
 * Native Android 12+ (`API 31+`) port of `Karthi1311/glassyui`'s
 * `SharedBlurController.java` + `glassy-ui.css` glass pipeline.
 *
 * Captures the rich charcoal/ivory Vermilion+cobalt ribbon stage (or contact
 * photo) once into a shared [RenderNode] filtered with `saturate(1.8)` + blur,
 * and every [GlassyLinearLayout] inside paints those real refracted/blurred
 * pixels aligned to its exact window coordinates beneath `--glassy-gloss`,
 * `--glassy-bevel` (with blue/pink chromatic dispersion), and `--glassy-specular`.
 */
class GlassyBackdropLayout(
    context: Context,
    private val isLight: Boolean,
    private val glassMode: String, // "off" | "clear" | "tinted"
) : FrameLayout(context) {

    val isGlassActive: Boolean = glassMode != "off"
    val isTinted: Boolean = glassMode == "tinted"

    private var stageView: View? = null
    private val blurCache = HashMap<Int, RenderNode>()
    private val backdropLoc = IntArray(2)
    private val surfaceLoc = IntArray(2)

    init {
        setWillNotDraw(!isGlassActive)
    }

    fun attachStageView(view: View) {
        stageView = view
    }

    fun invalidateBlurCache() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            for (node in blurCache.values) {
                node.discardDisplayList()
            }
            blurCache.clear()
        }
        invalidate()
    }

    /**
     * Draws the shared blurred+saturated backdrop into [canvas] aligned to [surfaceView].
     * Returns true when real GPU RenderNode blur was drawn (API 31+).
     */
    fun drawBlurredBackdrop(
        canvas: Canvas,
        surfaceView: View,
        blurRadiusPx: Float,
    ): Boolean {
        if (!isGlassActive || Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return false
        if (!canvas.isHardwareAccelerated) return false
        val src = stageView ?: return false
        val w = src.width
        val h = src.height
        if (w <= 0 || h <= 0) return false

        val key = blurRadiusPx.toInt().coerceIn(2, 120)
        val node = blurCache.getOrPut(key) {
            RenderNode("GlassySharedBackdrop_$key").apply {
                val satMatrix = ColorMatrix().apply { setSaturation(1.8f) }
                if (isLight) {
                    satMatrix.postConcat(
                        ColorMatrix(
                            floatArrayOf(
                                1.06f, 0f, 0f, 0f, 4f,
                                0f, 1.06f, 0f, 0f, 4f,
                                0f, 0f, 1.06f, 0f, 4f,
                                0f, 0f, 0f, 1f, 0f,
                            ),
                        ),
                    )
                } else {
                    satMatrix.postConcat(
                        ColorMatrix(
                            floatArrayOf(
                                0.94f, 0f, 0f, 0f, 8f,
                                0f, 0.94f, 0f, 0f, 8f,
                                0f, 0f, 0.94f, 0f, 8f,
                                0f, 0f, 0f, 1f, 0f,
                            ),
                        ),
                    )
                }
                val blurEffect = RenderEffect.createBlurEffect(
                    key.toFloat(),
                    key.toFloat(),
                    Shader.TileMode.CLAMP,
                )
                val satEffect = RenderEffect.createColorFilterEffect(
                    ColorMatrixColorFilter(satMatrix),
                )
                setRenderEffect(RenderEffect.createChainEffect(satEffect, blurEffect))
            }
        }

        if (!node.hasDisplayList() || node.width != w || node.height != h) {
            node.setPosition(0, 0, w, h)
            val rc = node.beginRecording(w, h)
            try {
                src.draw(rc)
            } finally {
                node.endRecording()
            }
        }

        src.getLocationInWindow(backdropLoc)
        surfaceView.getLocationInWindow(surfaceLoc)
        val dx = (backdropLoc[0] - surfaceLoc[0]).toFloat()
        val dy = (backdropLoc[1] - surfaceLoc[1]).toFloat()

        canvas.save()
        canvas.translate(dx, dy)
        canvas.drawRenderNode(node)
        canvas.restore()
        return true
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        invalidateBlurCache()
    }
}

/**
 * Ambient `glassyui` ribbon backdrop ("Glass needs something to bend") drawn on
 * charcoal `#1C1C1E` (dark) or ivory `#FAF9F7` (light) with sculptural Vermilion
 * (`#F04A28`) and cobalt (`#0067D9`) light fields — zero idle CPU once rendered.
 */
class GlassyStageView(
    context: Context,
    private val isLight: Boolean,
) : View(context) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 0f || h <= 0f) return

        canvas.drawColor(Color.parseColor(if (isLight) "#FAF9F7" else "#1C1C1E"))

        fun glow(cx: Float, cy: Float, radius: Float, rgb: Int, alpha: Int) {
            val mid = (alpha * 0.38f).toInt().coerceIn(0, 255)
            val c0 = Color.argb(alpha, Color.red(rgb), Color.green(rgb), Color.blue(rgb))
            val c1 = Color.argb(mid, Color.red(rgb), Color.green(rgb), Color.blue(rgb))
            paint.shader = RadialGradient(
                cx,
                cy,
                radius,
                intArrayOf(c0, c1, Color.TRANSPARENT),
                floatArrayOf(0f, 0.45f, 1f),
                Shader.TileMode.CLAMP,
            )
            canvas.drawCircle(cx, cy, radius, paint)
        }

        val vermilion = Color.parseColor("#F04A28")
        val cobalt = Color.parseColor("#0067D9")
        val slate = Color.parseColor(if (isLight) "#D8DEE9" else "#7E8296")

        // Sculptural glows aligned behind the avatar, quick-note pill, and 3x2 dock.
        glow(w * 0.84f, h * 0.22f, w * 0.72f, vermilion, if (isLight) 48 else 72)
        glow(w * 0.14f, h * 0.76f, w * 0.82f, cobalt, if (isLight) 54 else 92)
        glow(w * 0.88f, h * 0.84f, w * 0.74f, vermilion, if (isLight) 48 else 78)
        glow(w * 0.25f, h * 0.42f, w * 0.62f, slate, if (isLight) 60 else 32)
    }
}

/**
 * Exact native Android port of `glassy-ui.css` glass container: draws real
 * shared blurred backdrop pixels + clear/tinted fill + gloss + blue/pink
 * chromatic edge dispersion + top-left/bottom-right bevels + 1px specular ring.
 */
class GlassyLinearLayout(
    context: Context,
    private val backdrop: GlassyBackdropLayout?,
    private val cornerRadiusPx: Float,
    private val isOval: Boolean = false,
    private val blurRadiusDp: Float = 16f,
    private val isLight: Boolean = false,
    private val isTinted: Boolean = false,
) : LinearLayout(context) {

    var activeAccentFill: Int? = null
        set(value) {
            field = value
            invalidate()
        }

    var strokeOverride: Int? = null
        set(value) {
            field = value
            invalidate()
        }

    private val density = context.resources.displayMetrics.density
    private val clipPath = Path()
    private val bounds = RectF()
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val blurPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        maskFilter = BlurMaskFilter(2.5f * density, BlurMaskFilter.Blur.NORMAL)
    }

    init {
        setWillNotDraw(false)
    }

    override fun draw(canvas: Canvas) {
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 0f || h <= 0f || backdrop == null || !backdrop.isGlassActive) {
            super.draw(canvas)
            return
        }

        bounds.set(0f, 0f, w, h)
        clipPath.reset()
        val rad = if (isOval) Math.min(w, h) / 2f else cornerRadiusPx
        clipPath.addRoundRect(bounds, rad, rad, Path.Direction.CW)

        val save = canvas.save()
        canvas.clipPath(clipPath)

        // 1. Active solid fill OR real live RenderNode backdrop blur + clear/tinted token.
        val activeFill = activeAccentFill
        if (activeFill != null) {
            paint.shader = null
            paint.style = Paint.Style.FILL
            paint.color = activeFill
            canvas.drawRect(bounds, paint)
        } else {
            backdrop.drawBlurredBackdrop(canvas, this, blurRadiusDp * density)

            val fillAlpha = when {
                isTinted && isLight -> 140 // rgba(255,255,255,0.55)
                isTinted && !isLight -> 115 // rgba(28,28,30,0.45)
                isLight -> 46 // rgba(255,255,255,0.18)
                else -> 12 // rgba(255,255,255,0.047)
            }
            val fillColor = if (isTinted && !isLight) {
                Color.argb(fillAlpha, 28, 28, 30)
            } else {
                Color.argb(fillAlpha, 255, 255, 255)
            }
            paint.shader = null
            paint.style = Paint.Style.FILL
            paint.color = fillColor
            canvas.drawRect(bounds, paint)

            // 2. --glassy-gloss top sheen.
            paint.shader = LinearGradient(
                0f, 0f, 0f, h,
                intArrayOf(
                    Color.argb(if (isLight) 36 else 18, 255, 255, 255),
                    Color.TRANSPARENT,
                    Color.argb(if (isLight) 14 else 6, 255, 255, 255),
                ),
                floatArrayOf(0f, 0.45f, 1f),
                Shader.TileMode.CLAMP,
            )
            canvas.drawRect(bounds, paint)

            // 3. Chromatic edge dispersion (cool blue left, warm pink right).
            val edgeAlpha = if (isLight) 24 else 32
            blurPaint.strokeWidth = 3.2f * density
            blurPaint.shader = LinearGradient(
                0f, h / 2f, w, h / 2f,
                intArrayOf(
                    Color.argb(edgeAlpha, 80, 160, 255),
                    Color.TRANSPARENT,
                    Color.TRANSPARENT,
                ),
                floatArrayOf(0f, 0.35f, 1f),
                Shader.TileMode.CLAMP,
            )
            canvas.drawRoundRect(bounds, rad, rad, blurPaint)

            blurPaint.shader = LinearGradient(
                w, h / 2f, 0f, h / 2f,
                intArrayOf(
                    Color.argb(edgeAlpha, 255, 90, 150),
                    Color.TRANSPARENT,
                    Color.TRANSPARENT,
                ),
                floatArrayOf(0f, 0.35f, 1f),
                Shader.TileMode.CLAMP,
            )
            canvas.drawRoundRect(bounds, rad, rad, blurPaint)

            // 4. Soft inset inner glow + top-left / bottom-right specular bevel.
            blurPaint.strokeWidth = 2.0f * density
            blurPaint.shader = LinearGradient(
                0f, 0f, w, h,
                intArrayOf(
                    Color.argb(if (isLight) 180 else 76, 255, 255, 255),
                    Color.TRANSPARENT,
                    Color.TRANSPARENT,
                    Color.argb(if (isLight) 140 else 58, 255, 255, 255),
                ),
                floatArrayOf(0f, 0.32f, 0.68f, 1f),
                Shader.TileMode.CLAMP,
            )
            canvas.drawRoundRect(bounds, rad, rad, blurPaint)
        }

        canvas.restoreToCount(save)

        // Draw child icons/labels cleanly inside the glass surface.
        super.draw(canvas)

        // 5. Crisp 1px diagonal --glassy-specular ring on top of the rim.
        val strokeW = 1.0f * density
        val inset = strokeW / 2f
        val ringRect = RectF(inset, inset, w - inset, h - inset)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = strokeW
        val ov = strokeOverride
        if (ov != null) {
            paint.shader = null
            paint.color = ov
        } else {
            paint.shader = LinearGradient(
                0f, 0f, w, h,
                if (isLight) {
                    intArrayOf(
                        Color.argb(200, 255, 255, 255),
                        Color.argb(90, 255, 255, 255),
                        Color.argb(90, 255, 255, 255),
                        Color.argb(145, 255, 255, 255),
                    )
                } else {
                    intArrayOf(
                        Color.argb(115, 255, 255, 255),
                        Color.argb(20, 255, 255, 255),
                        Color.argb(20, 255, 255, 255),
                        Color.argb(60, 255, 255, 255),
                    )
                },
                floatArrayOf(0f, 0.32f, 0.68f, 1f),
                Shader.TileMode.CLAMP,
            )
        }
        canvas.drawRoundRect(ringRect, rad, rad, paint)
        paint.style = Paint.Style.FILL
    }
}
