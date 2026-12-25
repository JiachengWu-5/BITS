package com.birdnet.birdnet_live

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream

/**
 * Extracts periodic JPEG keyframes from a local video file using Android's
 * built-in [MediaMetadataRetriever] for offline batch video bird analysis.
 */
class VideoFrameExtractorChannel(messenger: BinaryMessenger) {
    companion object {
        const val CHANNEL = "com.birdnet/video_frames"
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "extractFrames") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val videoPath = call.argument<String>("videoPath")
            val outDir = call.argument<String>("outDir")
            val intervalMs = (call.argument<Number>("intervalMs")?.toLong() ?: 1000L).coerceAtLeast(250L)
            val maxFrames = (call.argument<Number>("maxFrames")?.toInt() ?: 15).coerceIn(1, 60)
            if (videoPath.isNullOrBlank() || outDir.isNullOrBlank()) {
                result.error("INVALID_ARG", "Missing 'videoPath' or 'outDir'", null)
                return@setMethodCallHandler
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
                            saveBitmap(frame, outFile)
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
                                saveBitmap(bmp, outFile)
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
    }

    private fun saveBitmap(bmp: Bitmap, outFile: File) {
        val maxSide = 1280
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
                scaled.compress(Bitmap.CompressFormat.JPEG, 90, fos)
            }
        } finally {
            if (scaled !== bmp) scaled.recycle()
            bmp.recycle()
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }
}
