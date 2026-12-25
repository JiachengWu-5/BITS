package com.birdnet.birdnet_live

import android.content.ContentValues
import android.content.Context
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.IOException

/**
 * Saves a local file into the user's visible media library / Downloads via
 * MediaStore (Android 10+) or public storage fallback (Android 9 and older).
 */
class MediaSaveChannel(
    private val context: Context,
    messenger: BinaryMessenger,
) {
    companion object {
        const val CHANNEL = "com.birdnet/media_save"
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "saveFile") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val path = call.argument<String>("path")
            val fileName = call.argument<String>("fileName")
            val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
            val subfolder = call.argument<String>("subfolder") ?: "BITS"
            if (path.isNullOrBlank()) {
                result.error("INVALID_ARG", "Missing 'path'", null)
                return@setMethodCallHandler
            }
            val src = File(path)
            if (!src.exists()) {
                result.error("NOT_FOUND", "File not found: $path", null)
                return@setMethodCallHandler
            }
            val name = if (fileName.isNullOrBlank()) src.name else fileName
            Thread {
                try {
                    val saved = saveToPublicStorage(src, name, mimeType, subfolder)
                    main.post { result.success(saved) }
                } catch (e: Throwable) {
                    main.post { result.error("SAVE_FAILED", e.message ?: e.toString(), null) }
                }
            }.start()
        }
    }

    private fun saveToPublicStorage(
        src: File,
        fileName: String,
        mimeType: String,
        subfolder: String,
    ): String {
        val safeFolder = subfolder.trim().trim('/').ifEmpty { "BITS" }
        val baseDirName = when {
            mimeType.startsWith("video/") -> Environment.DIRECTORY_MOVIES
            mimeType.startsWith("image/") -> Environment.DIRECTORY_PICTURES
            mimeType.startsWith("audio/") -> Environment.DIRECTORY_MUSIC
            else -> Environment.DIRECTORY_DOWNLOADS
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = context.contentResolver
            val collection = when {
                mimeType.startsWith("video/") ->
                    MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
                mimeType.startsWith("image/") ->
                    MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
                mimeType.startsWith("audio/") ->
                    MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
                else -> MediaStore.Downloads.EXTERNAL_CONTENT_URI
            }
            val relPath = "$baseDirName/$safeFolder"
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
                put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
                put(MediaStore.MediaColumns.RELATIVE_PATH, relPath)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = resolver.insert(collection, values)
                ?: throw IOException("Failed to create MediaStore entry for $fileName")
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    FileInputStream(src).use { input ->
                        input.copyTo(out, bufferSize = 1 shl 18)
                    }
                } ?: throw IOException("Failed to open output stream for $uri")
                values.clear()
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
            } catch (e: Throwable) {
                try {
                    resolver.delete(uri, null, null)
                } catch (_: Throwable) {}
                throw e
            }
            return "$relPath/$fileName"
        }

        @Suppress("DEPRECATION")
        val targetDir = File(Environment.getExternalStoragePublicDirectory(baseDirName), safeFolder)
        if (!targetDir.exists() && !targetDir.mkdirs()) {
            throw IOException("Could not create ${targetDir.absolutePath}")
        }
        var dst = File(targetDir, fileName)
        if (dst.exists()) {
            val dot = fileName.lastIndexOf('.')
            val stem = if (dot > 0) fileName.substring(0, dot) else fileName
            val ext = if (dot > 0) fileName.substring(dot) else ""
            dst = File(targetDir, "${stem}_${System.currentTimeMillis()}$ext")
        }
        src.copyTo(dst, overwrite = false)
        MediaScannerConnection.scanFile(
            context,
            arrayOf(dst.absolutePath),
            arrayOf(mimeType),
            null,
        )
        return dst.absolutePath
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }
}
