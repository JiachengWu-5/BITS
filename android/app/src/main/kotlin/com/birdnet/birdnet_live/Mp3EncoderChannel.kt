package com.birdnet.birdnet_live

import android.os.Handler
import android.os.Looper
import de.sciss.jump3r.Main as LameMain
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Encodes a PCM WAV file to MP3 using pure-Java LAME (`de.sciss:jump3r:1.0.5`).
 */
class Mp3EncoderChannel(messenger: BinaryMessenger) {
    companion object {
        const val CHANNEL = "com.birdnet/mp3_encoder"
        private val encodeLock = Any()
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "encodeWavToMp3") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val wavPath = call.argument<String>("wavPath")
            val mp3Path = call.argument<String>("mp3Path")
            val bitrate = (call.argument<Number>("bitrate")?.toInt() ?: 128).coerceIn(64, 320)
            if (wavPath.isNullOrBlank() || mp3Path.isNullOrBlank()) {
                result.error("INVALID_ARG", "Missing 'wavPath' or 'mp3Path'", null)
                return@setMethodCallHandler
            }
            Thread {
                try {
                    val src = File(wavPath)
                    if (!src.exists() || src.length() == 0L) {
                        main.post { result.success(false) }
                        return@Thread
                    }
                    val dst = File(mp3Path)
                    dst.parentFile?.mkdirs()
                    if (dst.exists()) dst.delete()
                    val code = synchronized(encodeLock) {
                        LameMain().run(
                            arrayOf("-b", bitrate.toString(), "-S", wavPath, mp3Path),
                        )
                    }
                    val ok = code == 0 && dst.exists() && dst.length() > 0L
                    if (!ok && dst.exists()) dst.delete()
                    main.post { result.success(ok) }
                } catch (e: Throwable) {
                    try { File(mp3Path).delete() } catch (_: Throwable) {}
                    main.post { result.error("ENCODE_FAILED", e.message ?: e.toString(), null) }
                }
            }.start()
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }
}
