package com.pdg.galaxymicrolaunchpad

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaPlayer
import java.io.File

internal class CompletionSoundPlayer(
    private val context: Context,
    private val soundFile: () -> File?,
    private val volume: () -> Float
) {
    private var completionNotificationPlayer: MediaPlayer? = null

    fun play() {
        playCompletionNotificationSound(soundFile())
    }

    private fun playCompletionNotificationSound(customFile: File?) {
        stopCompletionNotificationSound()
        val audioAttributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        val player = if (customFile == null) {
            MediaPlayer.create(context, R.raw.codex_completion_chime, audioAttributes, 0) ?: return
        } else {
            MediaPlayer().apply { setAudioAttributes(audioAttributes) }
        }
        completionNotificationPlayer = player
        val completionVolume = volume()
        player.setVolume(completionVolume, completionVolume)
        player.setOnCompletionListener { finishedPlayer ->
            if (completionNotificationPlayer === finishedPlayer) {
                completionNotificationPlayer = null
            }
            finishedPlayer.release()
        }
        player.setOnErrorListener { failedPlayer, _, _ ->
            if (completionNotificationPlayer === failedPlayer) completionNotificationPlayer = null
            failedPlayer.release()
            if (customFile != null) playCompletionNotificationSound(null)
            true
        }
        if (customFile == null) {
            runCatching { player.start() }.onFailure {
                if (completionNotificationPlayer === player) completionNotificationPlayer = null
                player.release()
            }
            return
        }
        player.setOnPreparedListener { preparedPlayer ->
            if (completionNotificationPlayer === preparedPlayer) preparedPlayer.start()
            else preparedPlayer.release()
        }
        runCatching {
            player.setDataSource(customFile.absolutePath)
            player.prepareAsync()
        }.onFailure {
            if (completionNotificationPlayer === player) completionNotificationPlayer = null
            player.release()
            playCompletionNotificationSound(null)
        }
    }

    private fun stopCompletionNotificationSound() {
        completionNotificationPlayer?.let { player ->
            runCatching { player.stop() }
            player.release()
        }
        completionNotificationPlayer = null
    }
}
