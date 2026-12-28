package com.birdnet.birdnet_live

import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.Surface
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * Lightweight zero-dependency Android video player backed by [MediaPlayer] and
 * Flutter's [TextureRegistry] for in-app playback of original and annotated
 * videos.
 */
class NativeVideoPlayerChannel(
    private val textureRegistry: TextureRegistry,
    messenger: BinaryMessenger,
) {
    companion object {
        const val CHANNEL = "com.birdnet/video_player"
    }

    private class PlayerHolder(
        val entry: TextureRegistry.SurfaceTextureEntry,
        val surface: Surface,
        val player: MediaPlayer,
        @Volatile var width: Int,
        @Volatile var height: Int,
        @Volatile var durationMs: Int,
        @Volatile var completed: Boolean = false,
    ) {
        fun release() {
            try { player.stop() } catch (_: Throwable) {}
            try { player.release() } catch (_: Throwable) {}
            try { surface.release() } catch (_: Throwable) {}
            try { entry.release() } catch (_: Throwable) {}
        }
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())
    private val nextId = AtomicInteger(1)
    private val players = ConcurrentHashMap<Int, PlayerHolder>()

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "create" -> handleCreate(call, result)
                "play" -> withPlayer(call, result) { h ->
                    h.completed = false
                    h.player.start()
                    result.success(true)
                }
                "pause" -> withPlayer(call, result) { h ->
                    if (h.player.isPlaying) h.player.pause()
                    result.success(true)
                }
                "seekTo" -> withPlayer(call, result) { h ->
                    val posMs = (call.argument<Number>("positionMs")?.toInt() ?: 0)
                        .coerceIn(0, maxOf(0, h.durationMs))
                    h.completed = false
                    // A preceding sync frame can be many seconds before the
                    // evidence. Keep the original fast seek for slider scrubbing.
                    if (call.argument<Boolean>("review") == true &&
                        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                    ) {
                        h.player.seekTo(posMs.toLong(), MediaPlayer.SEEK_CLOSEST)
                    } else {
                        h.player.seekTo(posMs)
                    }
                    result.success(true)
                }
                "setVolume" -> withPlayer(call, result) { h ->
                    val vol = (call.argument<Number>("volume")?.toFloat() ?: 1f).coerceIn(0f, 1f)
                    h.player.setVolume(vol, vol)
                    result.success(true)
                }
                "getState" -> withPlayer(call, result) { h ->
                    val pos = try { h.player.currentPosition } catch (_: Throwable) { 0 }
                    val playing = try { h.player.isPlaying } catch (_: Throwable) { false }
                    val dur = try { h.player.duration.takeIf { it > 0 } ?: h.durationMs } catch (_: Throwable) { h.durationMs }
                    h.durationMs = dur
                    result.success(
                        mapOf(
                            "positionMs" to pos.coerceAtLeast(0),
                            "durationMs" to dur.coerceAtLeast(0),
                            "isPlaying" to playing,
                            "isCompleted" to h.completed,
                        )
                    )
                }
                "dispose" -> {
                    val id = call.argument<Number>("playerId")?.toInt()
                    if (id != null) {
                        players.remove(id)?.release()
                    }
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun withPlayer(
        call: MethodCall,
        result: MethodChannel.Result,
        block: (PlayerHolder) -> Unit,
    ) {
        val id = call.argument<Number>("playerId")?.toInt()
        val holder = if (id != null) players[id] else null
        if (holder == null) {
            result.error("NO_PLAYER", "Player not found: $id", null)
            return
        }
        try {
            block(holder)
        } catch (e: Throwable) {
            result.error("PLAYER_ERROR", e.message ?: e.toString(), null)
        }
    }

    private fun handleCreate(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        val looping = call.argument<Boolean>("looping") ?: false
        if (path.isNullOrBlank() || !File(path).exists()) {
            result.error("NOT_FOUND", "Video file not found: $path", null)
            return
        }

        // TextureRegistry.createSurfaceTexture() must run on the main thread.
        val entry = textureRegistry.createSurfaceTexture()
        val surface = Surface(entry.surfaceTexture())
        val player = MediaPlayer()
        val playerId = nextId.getAndIncrement()

        Thread {
            try {
                var uprightW = 0
                var uprightH = 0
                var durationMs = 0
                val r = MediaMetadataRetriever()
                try {
                    r.setDataSource(path)
                    val rw = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
                    val rh = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
                    val rot = ((r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0) % 360 + 360) % 360
                    val swap = rot == 90 || rot == 270
                    uprightW = if (swap) rh else rw
                    uprightH = if (swap) rw else rh
                    durationMs = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toIntOrNull() ?: 0
                } catch (_: Throwable) {
                } finally {
                    try { r.release() } catch (_: Throwable) {}
                }

                player.setSurface(surface)
                player.setDataSource(path)
                player.isLooping = looping
                player.prepare()

                if (uprightW <= 0 || uprightH <= 0) {
                    uprightW = player.videoWidth.coerceAtLeast(1)
                    uprightH = player.videoHeight.coerceAtLeast(1)
                }
                if (durationMs <= 0) {
                    durationMs = player.duration.coerceAtLeast(0)
                }

                val holder = PlayerHolder(
                    entry = entry,
                    surface = surface,
                    player = player,
                    width = uprightW,
                    height = uprightH,
                    durationMs = durationMs,
                )
                player.setOnCompletionListener {
                    if (!player.isLooping) holder.completed = true
                }
                players[playerId] = holder
                main.post {
                    result.success(
                        mapOf(
                            "playerId" to playerId,
                            "textureId" to entry.id(),
                            "width" to holder.width,
                            "height" to holder.height,
                            "durationMs" to holder.durationMs,
                        )
                    )
                }
            } catch (e: Throwable) {
                try { player.release() } catch (_: Throwable) {}
                try { surface.release() } catch (_: Throwable) {}
                main.post {
                    try { entry.release() } catch (_: Throwable) {}
                    result.error("CREATE_FAILED", e.message ?: e.toString(), null)
                }
            }
        }.start()
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        val snapshot = players.values.toList()
        players.clear()
        snapshot.forEach { it.release() }
    }
}
