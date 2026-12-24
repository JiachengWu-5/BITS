package com.birdnet.birdnet_live

import android.Manifest
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream

/**
 * Saves an annotated identification JPEG into the public Pictures/BITS album
 * so it appears in the phone gallery. Android 10+ uses MediaStore and needs
 * no storage permission; older versions write the public Pictures folder.
 */
class GallerySaveChannel(
    private val context: Context,
    messenger: BinaryMessenger,
) {
    companion object {
        const val CHANNEL = "com.birdnet/gallery_save"
        private const val ALBUM = "BITS"
    }

    private val channel = MethodChannel(messenger, CHANNEL)

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "saveImage") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val bytes = call.argument<ByteArray>("bytes")
            val fileName = call.argument<String>("fileName")
            val mimeType = call.argument<String>("mimeType") ?: "image/jpeg"
            if (bytes == null || fileName.isNullOrBlank()) {
                result.error("INVALID_ARG", "Missing image bytes or file name", null)
                return@setMethodCallHandler
            }
            Thread {
                try {
                    val location = save(bytes, fileName, mimeType)
                    android.os.Handler(android.os.Looper.getMainLooper()).post {
                        result.success(location)
                    }
                } catch (e: NeedPermissionException) {
                    android.os.Handler(android.os.Looper.getMainLooper()).post {
                        result.error("NEED_PERMISSION", e.message, null)
                    }
                } catch (e: Throwable) {
                    android.os.Handler(android.os.Looper.getMainLooper()).post {
                        result.error("SAVE_FAILED", e.message ?: e.toString(), null)
                    }
                }
            }.start()
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }

    private class NeedPermissionException : Exception("Storage permission required")

    private fun save(bytes: ByteArray, fileName: String, mimeType: String): String {
        val safeName = fileName.replace(Regex("[\\\\/]+"), "_")
        return if (Build.VERSION.SDK_INT >= 29) {
            saveWithMediaStore(bytes, safeName, mimeType)
        } else {
            saveLegacy(bytes, safeName, mimeType)
        }
    }

    private fun saveWithMediaStore(
        bytes: ByteArray,
        fileName: String,
        mimeType: String,
    ): String {
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
            put(MediaStore.Images.Media.MIME_TYPE, mimeType)
            put(
                MediaStore.Images.Media.RELATIVE_PATH,
                Environment.DIRECTORY_PICTURES + "/" + ALBUM,
            )
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val collection = MediaStore.Images.Media.getContentUri(
            MediaStore.VOLUME_EXTERNAL_PRIMARY,
        )
        val uri = resolver.insert(collection, values)
            ?: throw IllegalStateException("无法写入相册")
        resolver.openOutputStream(uri)?.use { out ->
            out.write(bytes)
            out.flush()
        } ?: throw IllegalStateException("无法写入相册")
        values.clear()
        values.put(MediaStore.Images.Media.IS_PENDING, 0)
        resolver.update(uri, values, null, null)
        return "Pictures/$ALBUM/$fileName"
    }

    private fun saveLegacy(
        bytes: ByteArray,
        fileName: String,
        mimeType: String,
    ): String {
        if (context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE)
            != PackageManager.PERMISSION_GRANTED
        ) {
            throw NeedPermissionException()
        }
        val pictures = Environment.getExternalStoragePublicDirectory(
            Environment.DIRECTORY_PICTURES,
        )
        val album = File(pictures, ALBUM)
        if (!album.exists() && !album.mkdirs()) {
            throw IllegalStateException("无法创建相册文件夹")
        }
        val file = File(album, fileName)
        FileOutputStream(file).use { out ->
            out.write(bytes)
            out.flush()
        }
        MediaScannerConnection.scanFile(
            context,
            arrayOf(file.absolutePath),
            arrayOf(mimeType),
            null,
        )
        return "Pictures/$ALBUM/$fileName"
    }
}
