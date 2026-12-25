package com.birdnet.birdnet_live

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Rect
import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer
import kotlin.math.max

/**
 * Burns timed overlay images (detection boxes and labels rendered by Flutter
 * with the same painter the live preview uses) into a recorded video.
 *
 * Input: the raw recording plus a list of overlay PNGs (transparent, same
 * size as the displayed video) and, per overlay, the time in microseconds
 * from which it is shown (until the next one starts). The video is decoded
 * with MediaCodec, each frame is turned into a bitmap, rotated upright if the
 * file carries a rotation, the overlay active at that frame's presentation
 * time is drawn on top, and the result is re-encoded as H.264. Audio samples
 * are copied unchanged. Frame presentation times are kept, so labels stay in
 * sync with the picture.
 */
class VideoOverlayBurner(messenger: BinaryMessenger) {
    companion object {
        private const val TAG = "VideoOverlayBurner"
        const val CHANNEL = "com.birdnet/video_overlay"
        private const val TIMEOUT_US = 10_000L
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "burnOverlays") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val input = call.argument<String>("input")!!
            val output = call.argument<String>("output")!!
            val overlays = call.argument<List<String>>("overlays") ?: emptyList()
            val starts = (call.argument<List<Any>>("startsUs") ?: emptyList()).map { (it as Number).toLong() }
            Thread {
                try {
                    val info = burn(input, output, overlays, starts)
                    main.post { result.success(info) }
                } catch (e: Throwable) {
                    Log.e(TAG, "burn failed", e)
                    try { File(output).delete() } catch (_: Throwable) {}
                    main.post { result.error("BURN_FAILED", e.message ?: e.toString(), null) }
                }
            }.start()
        }
    }

    private fun progress(p: Double) {
        main.post { channel.invokeMethod("progress", p) }
    }

    private class Overlay(val path: String) {
        var bitmap: Bitmap? = null
        var w = 0
        var h = 0
        fun get(width: Int, height: Int): Bitmap? {
            if (path.isEmpty()) return null
            val b = bitmap
            if (b != null && w == width && h == height) return b
            b?.recycle()
            val src = BitmapFactory.decodeFile(path) ?: throw IllegalStateException("cannot decode overlay $path")
            val scaled = if (src.width == width && src.height == height) src
                else Bitmap.createScaledBitmap(src, width, height, true).also { if (it !== src) src.recycle() }
            bitmap = scaled; w = width; h = height
            return scaled
        }
        fun release() { bitmap?.recycle(); bitmap = null }
    }

    private fun rotationOf(path: String): Int {
        val r = MediaMetadataRetriever()
        return try {
            r.setDataSource(path)
            r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
        } catch (_: Throwable) {
            0
        } finally {
            try { r.release() } catch (_: Throwable) {}
        }
    }

    fun burn(input: String, output: String, overlayPaths: List<String>, startsUs: List<Long>): Map<String, Any> {
        val overlays = overlayPaths.map { Overlay(it) }
        val extractor = MediaExtractor()
        extractor.setDataSource(input)
        var videoTrack = -1
        var audioTrack = -1
        for (i in 0 until extractor.trackCount) {
            val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME) ?: continue
            if (videoTrack < 0 && mime.startsWith("video/")) videoTrack = i
            if (audioTrack < 0 && mime.startsWith("audio/")) audioTrack = i
        }
        if (videoTrack < 0) throw IllegalArgumentException("no video track")
        val inFormat = extractor.getTrackFormat(videoTrack)
        val mime = inFormat.getString(MediaFormat.KEY_MIME)!!
        val srcW = inFormat.getInteger(MediaFormat.KEY_WIDTH)
        val srcH = inFormat.getInteger(MediaFormat.KEY_HEIGHT)
        var rotation = if (inFormat.containsKey(MediaFormat.KEY_ROTATION)) inFormat.getInteger(MediaFormat.KEY_ROTATION) else rotationOf(input)
        rotation = ((rotation % 360) + 360) % 360
        val swap = rotation == 90 || rotation == 270
        val rawOutW = max(2, if (swap) srcH else srcW)
        val rawOutH = max(2, if (swap) srcW else srcH)
        // Cap oversized (e.g. 4K) imported videos to 1080p so MediaCodec stays
        // fast and avoids OOM while preserving crisp full-HD output.
        val longestRaw = max(rawOutW, rawOutH)
        val scaleFactor = if (longestRaw > 1920) 1920f / longestRaw.toFloat() else 1f
        val outW = max(2, (rawOutW * scaleFactor).toInt()) and 1.inv()
        val outH = max(2, (rawOutH * scaleFactor).toInt()) and 1.inv()
        val needsTransform = rotation != 0 || outW != srcW || outH != srcH
        val durationUs = if (inFormat.containsKey(MediaFormat.KEY_DURATION)) inFormat.getLong(MediaFormat.KEY_DURATION) else 0L
        val fps = if (inFormat.containsKey(MediaFormat.KEY_FRAME_RATE)) try { inFormat.getInteger(MediaFormat.KEY_FRAME_RATE) } catch (_: Throwable) { 30 } else 30
        val bitrate = max(6_000_000, (outW.toLong() * outH.toLong() * fps * 0.25).toInt()).coerceAtMost(18_000_000)

        val tmpVideo = File(output + ".video.tmp")
        var decoder: MediaCodec? = null
        var encoder: MediaCodec? = null
        var muxer: MediaMuxer? = null
        var argb: Bitmap? = null
        var rotatedBmp: Bitmap? = null
        var frames = 0
        try {
            decoder = MediaCodec.createDecoderByType(mime)
            decoder.configure(inFormat, null, null, 0)
            decoder.start()

            val encFormat = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, outW, outH)
            encFormat.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
            encFormat.setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            encFormat.setInteger(MediaFormat.KEY_FRAME_RATE, if (fps > 0) fps else 30)
            encFormat.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            encoder.configure(encFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encoder.start()

            muxer = MediaMuxer(tmpVideo.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            extractor.selectTrack(videoTrack)

            val state = MuxState(muxer)
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var decodeDone = false
            var encodeDone = false
            var overlayIdx = -1
            var lastProgress = 0.0
            val pixels = IntArray(srcW * srcH)
            val paint = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)
            val overlayRect = Rect(0, 0, outW, outH)
            val rotateMatrix = Matrix().apply {
                when (rotation) {
                    90 -> {
                        postRotate(90f)
                        postTranslate(srcH.toFloat(), 0f)
                    }
                    180 -> {
                        postRotate(180f)
                        postTranslate(srcW.toFloat(), srcH.toFloat())
                    }
                    270 -> {
                        postRotate(270f)
                        postTranslate(0f, srcW.toFloat())
                    }
                }
                if (outW != rawOutW || outH != rawOutH) {
                    postScale(outW.toFloat() / rawOutW.toFloat(), outH.toFloat() / rawOutH.toFloat())
                }
            }
            var argbCanvas: Canvas? = null
            var rotatedCanvas: Canvas? = null
            var guard = 0L

            while (!encodeDone) {
                guard++
                if (guard > 50_000_000L) throw IllegalStateException("transcode did not finish")
                // 1. Feed the decoder.
                if (!inputDone) {
                    val inIdx = decoder.dequeueInputBuffer(TIMEOUT_US)
                    if (inIdx >= 0) {
                        val buf = decoder.getInputBuffer(inIdx)!!
                        val n = extractor.readSampleData(buf, 0)
                        if (n < 0) {
                            decoder.queueInputBuffer(inIdx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            decoder.queueInputBuffer(inIdx, 0, n, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }
                // 2. Decoded frame -> bitmap -> overlay -> encoder.
                if (!decodeDone) {
                    val outIdx = decoder.dequeueOutputBuffer(info, TIMEOUT_US)
                    if (outIdx >= 0) {
                        val eos = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                        if (info.size > 0) {
                            val img = decoder.getOutputImage(outIdx)
                                ?: throw IllegalStateException("decoder did not return a YUV image")
                            if (argb == null) {
                                argb = Bitmap.createBitmap(srcW, srcH, Bitmap.Config.ARGB_8888)
                                if (rotation == 0) argbCanvas = Canvas(argb!!)
                            }
                            imageToBitmap(img, srcW, srcH, pixels, argb!!)
                            img.close()
                            val drawn: Bitmap
                            val drawnCanvas: Canvas
                            if (needsTransform) {
                                if (rotatedBmp == null) {
                                    rotatedBmp = Bitmap.createBitmap(outW, outH, Bitmap.Config.ARGB_8888)
                                    rotatedCanvas = Canvas(rotatedBmp!!)
                                }
                                rotatedCanvas!!.drawBitmap(argb!!, rotateMatrix, paint)
                                drawn = rotatedBmp!!
                                drawnCanvas = rotatedCanvas!!
                            } else {
                                drawn = argb!!
                                drawnCanvas = argbCanvas!!
                            }
                            // Overlay active at this presentation time.
                            val pts = info.presentationTimeUs
                            while (overlayIdx + 1 < overlays.size && startsUs[overlayIdx + 1] <= pts + 1000) {
                                if (overlayIdx >= 0) overlays[overlayIdx].release()
                                overlayIdx++
                            }
                            if (overlayIdx >= 0) {
                                val ov = overlays[overlayIdx].get(outW, outH)
                                if (ov != null) {
                                    drawnCanvas.drawBitmap(ov, null, overlayRect, paint)
                                }
                            }
                            queueEncoderBitmap(encoder, drawn, outW, outH, pts)
                            frames++
                            if (durationUs > 0) {
                                val p = (pts.toDouble() / durationUs).coerceIn(0.0, 1.0) * 0.98
                                if (p - lastProgress >= 0.02) { lastProgress = p; progress(p) }
                            }
                        }
                        decoder.releaseOutputBuffer(outIdx, false)
                        if (eos) {
                            decodeDone = true
                            queueEncoderEos(encoder)
                        }
                    }
                }
                // 3. Drain the encoder into the temp muxer.
                encodeDone = drainEncoder(encoder, state, info, !decodeDone)
            }
            state.finish()
        } finally {
            try { decoder?.stop() } catch (_: Throwable) {}
            try { decoder?.release() } catch (_: Throwable) {}
            try { encoder?.stop() } catch (_: Throwable) {}
            try { encoder?.release() } catch (_: Throwable) {}
            try { muxer?.release() } catch (_: Throwable) {}
            argb?.recycle()
            rotatedBmp?.recycle()
            extractor.release()
            overlays.forEach { it.release() }
        }

        // Remux temp video + original audio into the output.
        try {
            remux(tmpVideo.absolutePath, input, if (audioTrack >= 0) audioTrack else -1, output)
        } finally {
            tmpVideo.delete()
        }
        progress(1.0)
        return mapOf("frames" to frames, "width" to outW, "height" to outH, "rotation" to rotation)
    }

    private class MuxState(val muxer: MediaMuxer) {
        var track = -1
        var started = false
        fun finish() { if (started) muxer.stop() }
    }

    /** Returns true when the encoder reported end of stream. */
    private fun drainEncoder(encoder: MediaCodec, state: MuxState, info: MediaCodec.BufferInfo, waitForInput: Boolean): Boolean {
        while (true) {
            val idx = encoder.dequeueOutputBuffer(info, if (waitForInput) 0 else TIMEOUT_US)
            when {
                idx == MediaCodec.INFO_TRY_AGAIN_LATER -> return false
                idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    state.track = state.muxer.addTrack(encoder.outputFormat)
                    state.muxer.start()
                    state.started = true
                }
                idx >= 0 -> {
                    val buf = encoder.getOutputBuffer(idx)!!
                    if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) info.size = 0
                    if (info.size > 0 && state.started) {
                        buf.position(info.offset)
                        buf.limit(info.offset + info.size)
                        state.muxer.writeSampleData(state.track, buf, info)
                    }
                    encoder.releaseOutputBuffer(idx, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return true
                }
            }
        }
    }

    private fun queueEncoderEos(encoder: MediaCodec) {
        while (true) {
            val idx = encoder.dequeueInputBuffer(TIMEOUT_US)
            if (idx >= 0) {
                encoder.queueInputBuffer(idx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                return
            }
        }
    }

    private var encPixels = IntArray(0)
    private var yInArr = ByteArray(0)
    private var uInArr = ByteArray(0)
    private var vInArr = ByteArray(0)
    private var yOutArr = ByteArray(0)
    private var uOutArr = ByteArray(0)
    private var vOutArr = ByteArray(0)

    private fun readPlaneBytes(buffer: ByteBuffer, dst: ByteArray): ByteArray {
        val dup = buffer.duplicate()
        dup.rewind()
        val len = dup.remaining()
        val out = if (dst.size < len) ByteArray(len) else dst
        dup.get(out, 0, len)
        return out
    }

    private fun queueEncoderBitmap(encoder: MediaCodec, bmp: Bitmap, w: Int, h: Int, pts: Long) {
        while (true) {
            val idx = encoder.dequeueInputBuffer(TIMEOUT_US)
            if (idx >= 0) {
                val img = encoder.getInputImage(idx)
                    ?: throw IllegalStateException("encoder does not accept flexible YUV input")
                if (encPixels.size < w * h) encPixels = IntArray(w * h)
                val px = encPixels
                if (bmp.width == w && bmp.height == h) {
                    bmp.getPixels(px, 0, w, 0, 0, w, h)
                } else {
                    // Odd source dimensions were rounded down to even.
                    bmp.getPixels(px, 0, w, 0, 0, w.coerceAtMost(bmp.width), h.coerceAtMost(bmp.height))
                }
                bitmapPixelsToImage(px, w, h, img)
                val size = w * h * 3 / 2
                encoder.queueInputBuffer(idx, 0, size, pts, 0)
                return
            }
        }
    }

    /** YUV_420_888 (decoder output) -> ARGB bitmap, BT.601 limited range. */
    private fun imageToBitmap(img: Image, w: Int, h: Int, pixels: IntArray, out: Bitmap) {
        val crop = img.cropRect
        val cropTop = crop.top
        val cropLeft = crop.left
        val maxY = crop.bottom - 1
        val maxX = crop.right - 1
        val yP = img.planes[0]; val uP = img.planes[1]; val vP = img.planes[2]
        val yB = yP.buffer; val uB = uP.buffer; val vB = vP.buffer
        val yCap = yB.capacity(); val uCap = uB.capacity(); val vCap = vB.capacity()
        yInArr = readPlaneBytes(yB, yInArr)
        uInArr = readPlaneBytes(uB, uInArr)
        vInArr = readPlaneBytes(vB, vInArr)
        val yArr = yInArr; val uArr = uInArr; val vArr = vInArr
        val yRow = yP.rowStride; val yPix = yP.pixelStride
        val uRow = uP.rowStride; val uPix = uP.pixelStride
        val vRow = vP.rowStride; val vPix = vP.pixelStride
        val clampCoords = cropTop != 0 || cropLeft != 0 || crop.bottom < h || crop.right < w
        var o = 0
        for (j in 0 until h) {
            val sy = if (clampCoords) (j + cropTop).coerceAtMost(maxY) else j
            val cy = sy shr 1
            val yRowOff = sy * yRow
            val uRowOff = cy * uRow
            val vRowOff = cy * vRow
            for (i in 0 until w) {
                val sx = if (clampCoords) (i + cropLeft).coerceAtMost(maxX) else i
                val cx = sx shr 1
                val yi = yRowOff + sx * yPix
                val ui = uRowOff + cx * uPix
                val vi = vRowOff + cx * vPix
                val y = if (yi < yCap) yArr[yi].toInt() and 0xff else 16
                val u = if (ui < uCap) uArr[ui].toInt() and 0xff else 128
                val v = if (vi < vCap) vArr[vi].toInt() and 0xff else 128
                val c = y - 16
                val d = u - 128
                val e = v - 128
                val yTerm = 298 * c + 128
                var r = (yTerm + 409 * e) shr 8
                var g = (yTerm - 100 * d - 208 * e) shr 8
                var b = (yTerm + 516 * d) shr 8
                if (r < 0) r = 0 else if (r > 255) r = 255
                if (g < 0) g = 0 else if (g > 255) g = 255
                if (b < 0) b = 0 else if (b > 255) b = 255
                pixels[o++] = (0xff shl 24) or (r shl 16) or (g shl 8) or b
            }
        }
        out.setPixels(pixels, 0, w, 0, 0, w, h)
    }

    /** ARGB pixels -> encoder input image (handles planar and semi-planar). */
    private fun bitmapPixelsToImage(px: IntArray, w: Int, h: Int, img: Image) {
        val yP = img.planes[0]; val uP = img.planes[1]; val vP = img.planes[2]
        val yB = yP.buffer; val uB = uP.buffer; val vB = vP.buffer
        val yRowStride = yP.rowStride
        val yPixStride = yP.pixelStride
        if (yPixStride == 1) {
            val yLen = if (h > 0 && w > 0) (h - 1) * yRowStride + w else 0
            if (yOutArr.size < yLen) yOutArr = ByteArray(yLen)
            val yArr = yOutArr
            for (j in 0 until h) {
                val yRow = j * yRowStride
                val base = j * w
                for (i in 0 until w) {
                    val p = px[base + i]
                    val r = (p shr 16) and 0xff; val g = (p shr 8) and 0xff; val b = p and 0xff
                    yArr[yRow + i] = (((66 * r + 129 * g + 25 * b + 128) shr 8) + 16).toByte()
                }
            }
            val dupY = yB.duplicate()
            dupY.clear()
            dupY.put(yArr, 0, yLen.coerceAtMost(dupY.remaining()))
        } else {
            for (j in 0 until h) {
                val yRow = j * yRowStride
                val base = j * w
                for (i in 0 until w) {
                    val p = px[base + i]
                    val r = (p shr 16) and 0xff; val g = (p shr 8) and 0xff; val b = p and 0xff
                    val y = ((66 * r + 129 * g + 25 * b + 128) shr 8) + 16
                    yB.put(yRow + i * yPixStride, y.toByte())
                }
            }
        }

        val hw = w / 2
        val hh = h / 2
        val uRowStride = uP.rowStride
        val uPixStride = uP.pixelStride
        val vRowStride = vP.rowStride
        val vPixStride = vP.pixelStride
        if (uPixStride == 1 && vPixStride == 1) {
            val uLen = if (hh > 0 && hw > 0) (hh - 1) * uRowStride + hw else 0
            val vLen = if (hh > 0 && hw > 0) (hh - 1) * vRowStride + hw else 0
            if (uOutArr.size < uLen) uOutArr = ByteArray(uLen)
            if (vOutArr.size < vLen) vOutArr = ByteArray(vLen)
            val uArr = uOutArr; val vArr = vOutArr
            for (j in 0 until hh) {
                val r0Base = (2 * j) * w
                val r1Base = r0Base + w
                val uRow = j * uRowStride
                val vRow = j * vRowStride
                for (i in 0 until hw) {
                    val col = 2 * i
                    val p00 = px[r0Base + col]; val p01 = px[r0Base + col + 1]
                    val p10 = px[r1Base + col]; val p11 = px[r1Base + col + 1]
                    val r = (((p00 shr 16) and 0xff) + ((p01 shr 16) and 0xff) + ((p10 shr 16) and 0xff) + ((p11 shr 16) and 0xff)) shr 2
                    val g = (((p00 shr 8) and 0xff) + ((p01 shr 8) and 0xff) + ((p10 shr 8) and 0xff) + ((p11 shr 8) and 0xff)) shr 2
                    val b = ((p00 and 0xff) + (p01 and 0xff) + (p10 and 0xff) + (p11 and 0xff)) shr 2
                    uArr[uRow + i] = (((-38 * r - 74 * g + 112 * b + 128) shr 8) + 128).toByte()
                    vArr[vRow + i] = (((112 * r - 94 * g - 18 * b + 128) shr 8) + 128).toByte()
                }
            }
            val dupU = uB.duplicate(); dupU.clear(); dupU.put(uArr, 0, uLen.coerceAtMost(dupU.remaining()))
            val dupV = vB.duplicate(); dupV.clear(); dupV.put(vArr, 0, vLen.coerceAtMost(dupV.remaining()))
        } else {
            // Semi-planar NV12/NV21: uB and vB share underlying memory, so write
            // each element directly at its exact stride offset.
            for (j in 0 until hh) {
                val r0Base = (2 * j) * w
                val r1Base = r0Base + w
                val uRow = j * uRowStride
                val vRow = j * vRowStride
                for (i in 0 until hw) {
                    val col = 2 * i
                    val p00 = px[r0Base + col]; val p01 = px[r0Base + col + 1]
                    val p10 = px[r1Base + col]; val p11 = px[r1Base + col + 1]
                    val r = (((p00 shr 16) and 0xff) + ((p01 shr 16) and 0xff) + ((p10 shr 16) and 0xff) + ((p11 shr 16) and 0xff)) shr 2
                    val g = (((p00 shr 8) and 0xff) + ((p01 shr 8) and 0xff) + ((p10 shr 8) and 0xff) + ((p11 shr 8) and 0xff)) shr 2
                    val b = ((p00 and 0xff) + (p01 and 0xff) + (p10 and 0xff) + (p11 and 0xff)) shr 2
                    val u = ((-38 * r - 74 * g + 112 * b + 128) shr 8) + 128
                    val v = ((112 * r - 94 * g - 18 * b + 128) shr 8) + 128
                    uB.put(uRow + i * uPixStride, u.toByte())
                    vB.put(vRow + i * vPixStride, v.toByte())
                }
            }
        }
    }

    private fun remux(videoFile: String, original: String, audioTrack: Int, output: String) {
        val vEx = MediaExtractor()
        val aEx = MediaExtractor()
        var muxer: MediaMuxer? = null
        try {
            vEx.setDataSource(videoFile)
            var vt = -1
            for (i in 0 until vEx.trackCount) {
                if ((vEx.getTrackFormat(i).getString(MediaFormat.KEY_MIME) ?: "").startsWith("video/")) { vt = i; break }
            }
            if (vt < 0) throw IllegalStateException("encoded video track missing")
            vEx.selectTrack(vt)
            muxer = MediaMuxer(output, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            val outV = muxer.addTrack(vEx.getTrackFormat(vt))
            var outA = -1
            if (audioTrack >= 0) {
                try {
                    aEx.setDataSource(original)
                    aEx.selectTrack(audioTrack)
                    outA = muxer.addTrack(aEx.getTrackFormat(audioTrack))
                } catch (e: Throwable) {
                    Log.w(TAG, "skipping audio track incompatible with mp4 muxer", e)
                    outA = -1
                }
            }
            muxer.start()
            val buf = ByteBuffer.allocate(4 * 1024 * 1024)
            val info = MediaCodec.BufferInfo()
            fun copy(ex: MediaExtractor, track: Int) {
                while (true) {
                    val n = ex.readSampleData(buf, 0)
                    if (n < 0) break
                    info.offset = 0
                    info.size = n
                    info.presentationTimeUs = ex.sampleTime
                    info.flags = if (ex.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                    muxer.writeSampleData(track, buf, info)
                    ex.advance()
                }
            }
            copy(vEx, outV)
            if (outA >= 0) {
                try {
                    copy(aEx, outA)
                } catch (e: Throwable) {
                    Log.w(TAG, "audio remux interrupted; keeping video track", e)
                }
            }
            muxer.stop()
        } finally {
            try { muxer?.release() } catch (_: Throwable) {}
            vEx.release()
            aEx.release()
        }
    }
}
