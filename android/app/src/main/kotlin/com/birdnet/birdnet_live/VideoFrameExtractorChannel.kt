package com.birdnet.birdnet_live

import android.graphics.Bitmap
import android.graphics.Matrix
import android.graphics.Paint
import android.media.Image
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.max

/**
 * Extracts keyframes and sequential timed frames from a local video file for
 * offline batch video bird analysis and per-frame video annotation.
 */
class VideoFrameExtractorChannel(messenger: BinaryMessenger) {
    companion object {
        private const val TAG = "VideoFrameExtractor"
        const val CHANNEL = "com.birdnet/video_frames"
        private const val TIMEOUT_US = 10_000L
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())
    private val cancelFlag = AtomicBoolean(false)

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "extractFrames" -> handleExtractFrames(call, result)
                "getVideoInfo" -> handleGetVideoInfo(call, result)
                "cancelDecode" -> {
                    cancelFlag.set(true)
                    result.success(true)
                }
                "decodeTimedFrames" -> handleDecodeTimedFrames(call, result)
                else -> result.notImplemented()
            }
        }
    }

    private fun handleExtractFrames(
        call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result,
    ) {
        val videoPath = call.argument<String>("videoPath")
        val outDir = call.argument<String>("outDir")
        val intervalMs = (call.argument<Number>("intervalMs")?.toLong() ?: 1000L).coerceAtLeast(250L)
        val maxFrames = (call.argument<Number>("maxFrames")?.toInt() ?: 15).coerceIn(1, 60)
        if (videoPath.isNullOrBlank() || outDir.isNullOrBlank()) {
            result.error("INVALID_ARG", "Missing 'videoPath' or 'outDir'", null)
            return
        }
        Thread {
            val retriever = MediaMetadataRetriever()
            val saved = mutableListOf<String>()
            try {
                val dir = File(outDir)
                if (!dir.exists()) dir.mkdirs()
                retriever.setDataSource(videoPath)
                val durationMs = retriever
                    .extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                    ?.toLongOrNull() ?: 0L
                if (durationMs <= 0L) {
                    val frame = retriever.getFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                    if (frame != null) {
                        val outFile = File(dir, "frame_000.jpg")
                        saveBitmap(frame, outFile, maxSide = 1280, quality = 90)
                        saved.add(outFile.absolutePath)
                    }
                } else {
                    val stepMs = maxOf(intervalMs, (durationMs + maxFrames - 1) / maxFrames)
                    var idx = 0
                    var tMs = 0L
                    while (tMs < durationMs && idx < maxFrames) {
                        val bmp = retriever.getFrameAtTime(
                            tMs * 1000L,
                            MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                        )
                        if (bmp != null) {
                            val outFile = File(dir, "frame_%03d.jpg".format(idx))
                            saveBitmap(bmp, outFile, maxSide = 1280, quality = 90)
                            saved.add(outFile.absolutePath)
                            idx++
                        }
                        tMs += stepMs
                    }
                }
                main.post { result.success(saved) }
            } catch (e: Throwable) {
                main.post { result.error("EXTRACT_FAILED", e.message ?: e.toString(), null) }
            } finally {
                try { retriever.release() } catch (_: Throwable) {}
            }
        }.start()
    }

    private fun handleGetVideoInfo(
        call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result,
    ) {
        val videoPath = call.argument<String>("videoPath")
        if (videoPath.isNullOrBlank()) {
            result.error("INVALID_ARG", "Missing 'videoPath'", null)
            return
        }
        Thread {
            try {
                val info = readVideoInfo(videoPath)
                main.post { result.success(info) }
            } catch (e: Throwable) {
                main.post { result.error("INFO_FAILED", e.message ?: e.toString(), null) }
            }
        }.start()
    }

    private fun readVideoInfo(videoPath: String): Map<String, Any> {
        val retriever = MediaMetadataRetriever()
        val extractor = MediaExtractor()
        try {
            retriever.setDataSource(videoPath)
            val rawW = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
            val rawH = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
            val rotation = normalizeRotation(
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
            )
            val durationMs = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            var fps = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_CAPTURE_FRAMERATE)?.toDoubleOrNull() ?: 0.0

            var trackW = rawW
            var trackH = rawH
            try {
                extractor.setDataSource(videoPath)
                for (i in 0 until extractor.trackCount) {
                    val fmt = extractor.getTrackFormat(i)
                    val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                    if (mime.startsWith("video/")) {
                        if (trackW <= 0 && fmt.containsKey(MediaFormat.KEY_WIDTH)) {
                            trackW = fmt.getInteger(MediaFormat.KEY_WIDTH)
                        }
                        if (trackH <= 0 && fmt.containsKey(MediaFormat.KEY_HEIGHT)) {
                            trackH = fmt.getInteger(MediaFormat.KEY_HEIGHT)
                        }
                        if (fps <= 0.0 && fmt.containsKey(MediaFormat.KEY_FRAME_RATE)) {
                            fps = try {
                                fmt.getInteger(MediaFormat.KEY_FRAME_RATE).toDouble()
                            } catch (_: Throwable) {
                                try { fmt.getFloat(MediaFormat.KEY_FRAME_RATE).toDouble() } catch (_: Throwable) { 0.0 }
                            }
                        }
                        break
                    }
                }
            } catch (_: Throwable) {}

            val swap = rotation == 90 || rotation == 270
            val uprightW = if (swap) trackH else trackW
            val uprightH = if (swap) trackW else trackH
            val safeFps = if (fps > 0.5 && fps <= 240.0) fps else 30.0
            return mapOf(
                "width" to uprightW,
                "height" to uprightH,
                "rotation" to rotation,
                "durationMs" to durationMs,
                "fps" to safeFps,
            )
        } finally {
            try { retriever.release() } catch (_: Throwable) {}
            try { extractor.release() } catch (_: Throwable) {}
        }
    }

    private fun handleDecodeTimedFrames(
        call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result,
    ) {
        val videoPath = call.argument<String>("videoPath")
        val outDir = call.argument<String>("outDir")
        val frameStride = (call.argument<Number>("frameStride")?.toInt() ?: 1).coerceAtLeast(1)
        val maxSide = (call.argument<Number>("maxSide")?.toInt() ?: 640).coerceAtLeast(128)
        val maxFrames = (call.argument<Number>("maxFrames")?.toInt() ?: 1500).coerceIn(1, 5000)
        if (videoPath.isNullOrBlank() || outDir.isNullOrBlank()) {
            result.error("INVALID_ARG", "Missing 'videoPath' or 'outDir'", null)
            return
        }
        cancelFlag.set(false)
        Thread {
            try {
                val res = decodeTimedFrames(videoPath, outDir, frameStride, maxSide, maxFrames)
                main.post { result.success(res) }
            } catch (e: Throwable) {
                Log.e(TAG, "decodeTimedFrames failed", e)
                main.post { result.error("DECODE_FAILED", e.message ?: e.toString(), null) }
            }
        }.start()
    }

    private fun decodeTimedFrames(
        videoPath: String,
        outDir: String,
        frameStride: Int,
        maxSide: Int,
        maxFrames: Int,
    ): Map<String, Any> {
        val dir = File(outDir)
        if (!dir.exists()) dir.mkdirs()

        val extractor = MediaExtractor()
        var decoder: MediaCodec? = null
        var argb: Bitmap? = null
        var outBmp: Bitmap? = null
        var yInArr = ByteArray(0)
        var uInArr = ByteArray(0)
        var vInArr = ByteArray(0)
        val framesOut = mutableListOf<Map<String, Any>>()

        try {
            extractor.setDataSource(videoPath)
            var videoTrack = -1
            for (i in 0 until extractor.trackCount) {
                val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("video/")) {
                    videoTrack = i
                    break
                }
            }
            if (videoTrack < 0) throw IllegalArgumentException("No video track found")
            val inFormat = extractor.getTrackFormat(videoTrack)
            val mime = inFormat.getString(MediaFormat.KEY_MIME)!!
            val srcW = inFormat.getInteger(MediaFormat.KEY_WIDTH)
            val srcH = inFormat.getInteger(MediaFormat.KEY_HEIGHT)
            val rotation = normalizeRotation(
                if (inFormat.containsKey(MediaFormat.KEY_ROTATION)) {
                    inFormat.getInteger(MediaFormat.KEY_ROTATION)
                } else {
                    rotationOf(videoPath)
                }
            )
            val durationUs = if (inFormat.containsKey(MediaFormat.KEY_DURATION)) {
                inFormat.getLong(MediaFormat.KEY_DURATION)
            } else {
                0L
            }
            val fps = if (inFormat.containsKey(MediaFormat.KEY_FRAME_RATE)) {
                try {
                    inFormat.getInteger(MediaFormat.KEY_FRAME_RATE).toDouble()
                } catch (_: Throwable) {
                    try { inFormat.getFloat(MediaFormat.KEY_FRAME_RATE).toDouble() } catch (_: Throwable) { 30.0 }
                }
            } else {
                30.0
            }

            val swap = rotation == 90 || rotation == 270
            val uprightW = if (swap) srcH else srcW
            val uprightH = if (swap) srcW else srcH
            val longest = max(uprightW, uprightH)
            val scale = if (longest > maxSide && longest > 0) maxSide.toFloat() / longest.toFloat() else 1f
            val dstW = max(2, (uprightW * scale).toInt())
            val dstH = max(2, (uprightH * scale).toInt())

            val matrix = Matrix().apply {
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
                if (scale != 1f) {
                    postScale(dstW.toFloat() / uprightW.toFloat(), dstH.toFloat() / uprightH.toFloat())
                }
            }
            val paint = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)
            val pixels = IntArray(srcW * srcH)
            val needsTransform = rotation != 0 || dstW != srcW || dstH != srcH

            extractor.selectTrack(videoTrack)
            decoder = MediaCodec.createDecoderByType(mime)
            decoder.configure(inFormat, null, null, 0)
            decoder.start()

            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var outputDone = false
            var decodedIdx = 0
            var kept = 0
            var lastProgress = -1.0

            while (!outputDone && !cancelFlag.get() && kept < maxFrames) {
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

                val outIdx = decoder.dequeueOutputBuffer(info, TIMEOUT_US)
                if (outIdx >= 0) {
                    val eos = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                    if (info.size > 0 && !cancelFlag.get()) {
                        val shouldKeep = (decodedIdx % frameStride == 0) && kept < maxFrames
                        if (shouldKeep) {
                            val img = decoder.getOutputImage(outIdx)
                            if (img != null) {
                                try {
                                    if (argb == null) {
                                        argb = Bitmap.createBitmap(srcW, srcH, Bitmap.Config.ARGB_8888)
                                    }
                                    yInArr = readPlaneBytes(img.planes[0].buffer, yInArr)
                                    uInArr = readPlaneBytes(img.planes[1].buffer, uInArr)
                                    vInArr = readPlaneBytes(img.planes[2].buffer, vInArr)
                                    yuvImageToBitmap(img, srcW, srcH, yInArr, uInArr, vInArr, pixels, argb!!)
                                } finally {
                                    img.close()
                                }
                                val toSave: Bitmap
                                if (needsTransform) {
                                    if (outBmp == null) {
                                        outBmp = Bitmap.createBitmap(dstW, dstH, Bitmap.Config.ARGB_8888)
                                    }
                                    val canvas = android.graphics.Canvas(outBmp!!)
                                    canvas.drawBitmap(argb!!, matrix, paint)
                                    toSave = outBmp!!
                                } else {
                                    toSave = argb!!
                                }
                                val outFile = File(dir, "f_%06d.jpg".format(kept))
                                FileOutputStream(outFile).use { fos ->
                                    toSave.compress(Bitmap.CompressFormat.JPEG, 85, fos)
                                }
                                framesOut.add(
                                    mapOf(
                                        "path" to outFile.absolutePath,
                                        "timeUs" to info.presentationTimeUs,
                                    )
                                )
                                kept++
                            }
                        }
                        decodedIdx++
                        if (durationUs > 0) {
                            val p = (info.presentationTimeUs.toDouble() / durationUs).coerceIn(0.0, 1.0)
                            if (p - lastProgress >= 0.03) {
                                lastProgress = p
                                main.post { channel.invokeMethod("decodeProgress", p) }
                            }
                        }
                    }
                    decoder.releaseOutputBuffer(outIdx, false)
                    if (eos) outputDone = true
                }
            }

            main.post { channel.invokeMethod("decodeProgress", 1.0) }
            val safeFps = if (fps > 0.5 && fps <= 240.0) fps else 30.0
            return mapOf(
                "width" to uprightW,
                "height" to uprightH,
                "durationUs" to durationUs,
                "fps" to safeFps,
                "totalFrames" to decodedIdx,
                "cancelled" to cancelFlag.get(),
                "frames" to framesOut,
            )
        } finally {
            try { decoder?.stop() } catch (_: Throwable) {}
            try { decoder?.release() } catch (_: Throwable) {}
            try { extractor.release() } catch (_: Throwable) {}
            argb?.recycle()
            outBmp?.recycle()
        }
    }

    private fun readPlaneBytes(buffer: java.nio.ByteBuffer, dst: ByteArray): ByteArray {
        val dup = buffer.duplicate()
        dup.rewind()
        val len = dup.remaining()
        val out = if (dst.size < len) ByteArray(len) else dst
        dup.get(out, 0, len)
        return out
    }

    private fun yuvImageToBitmap(
        img: Image,
        w: Int,
        h: Int,
        yArr: ByteArray,
        uArr: ByteArray,
        vArr: ByteArray,
        pixels: IntArray,
        out: Bitmap,
    ) {
        val crop = img.cropRect
        val cropTop = crop.top
        val cropLeft = crop.left
        val maxY = crop.bottom - 1
        val maxX = crop.right - 1
        val yP = img.planes[0]
        val uP = img.planes[1]
        val vP = img.planes[2]
        val yRow = yP.rowStride
        val yPix = yP.pixelStride
        val uRow = uP.rowStride
        val uPix = uP.pixelStride
        val vRow = vP.rowStride
        val vPix = vP.pixelStride
        val yCap = yArr.size
        val uCap = uArr.size
        val vCap = vArr.size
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
                val y = if (yi in 0 until yCap) yArr[yi].toInt() and 0xff else 16
                val u = if (ui in 0 until uCap) uArr[ui].toInt() and 0xff else 128
                val v = if (vi in 0 until vCap) vArr[vi].toInt() and 0xff else 128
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

    private fun normalizeRotation(deg: Int): Int = ((deg % 360) + 360) % 360

    private fun saveBitmap(bmp: Bitmap, outFile: File, maxSide: Int, quality: Int) {
        val w = bmp.width
        val h = bmp.height
        val longest = maxOf(w, h)
        val scaled = if (longest > maxSide && longest > 0) {
            val s = maxSide.toFloat() / longest.toFloat()
            val nw = maxOf(1, (w * s).toInt())
            val nh = maxOf(1, (h * s).toInt())
            Bitmap.createScaledBitmap(bmp, nw, nh, true)
        } else {
            bmp
        }
        try {
            FileOutputStream(outFile).use { fos ->
                scaled.compress(Bitmap.CompressFormat.JPEG, quality, fos)
            }
        } finally {
            if (scaled !== bmp) scaled.recycle()
            bmp.recycle()
        }
    }

    fun dispose() {
        cancelFlag.set(true)
        channel.setMethodCallHandler(null)
    }
}
