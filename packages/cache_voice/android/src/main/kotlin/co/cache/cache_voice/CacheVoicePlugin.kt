package co.cache.cache_voice

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * Plays the navigation voice's speech (16-bit mono PCM) with an AudioTrack.
 *
 * The attributes and the focus are the ones the phone's own voice is given in the app (flutter_tts setAudioAttributesForNavigation:
 * USAGE_ASSISTANCE_NAVIGATION_GUIDANCE, CONTENT_TYPE_SPEECH) and the ones the Android Auto side holds while it prompts
 * (car/CarAudio.kt: AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK). The focus is taken for a prompt when none is held and kept until Dart says
 * the queue of prompts is empty ("release") or stops ("stop").
 *
 * Methods: play {pcm: bytes, rate: int} -> true when it played to the end, false when stopped; stop; release. Nothing here logs or
 * keeps the words of a prompt (it never has them).
 */
class CacheVoicePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var context: Context? = null
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()

    /** Bumped by every stop: a play that began before it ends at once. */
    private val generation = AtomicInteger(0)

    @Volatile
    private var track: AudioTrack? = null
    private val focusLock = Any()
    private var focus: AudioFocusRequest? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        stopNow()
        releaseFocus()
        context = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "play" -> {
                val pcm = call.argument<ByteArray>("pcm")
                val rate = call.argument<Int>("rate")
                if (pcm == null || rate == null || rate <= 0) {
                    result.error("bad_arguments", "play needs pcm and rate", null)
                    return
                }
                val mine = generation.get()
                worker.execute {
                    val outcome = try {
                        play(pcm, rate, mine)
                    } catch (e: Exception) {
                        Log.w(TAG, "playback failed: ${e.javaClass.simpleName}")
                        main.post { result.error("play_failed", e.javaClass.simpleName, null) }
                        return@execute
                    }
                    main.post { result.success(outcome) }
                }
            }
            "stop" -> {
                stopNow()
                releaseFocus()
                result.success(null)
            }
            "release" -> {
                releaseFocus()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** Plays [pcm] and returns true when it played to the end, false when a stop came first. Runs on the worker. */
    private fun play(pcm: ByteArray, rate: Int, mine: Int): Boolean {
        if (generation.get() != mine) return false
        val frames = pcm.size / 2
        if (frames == 0) return true
        val shorts = ShortArray(frames)
        for (i in 0 until frames) {
            shorts[i] = ((pcm[2 * i].toInt() and 0xFF) or (pcm[2 * i + 1].toInt() shl 8)).toShort()
        }
        val min = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val t = AudioTrack.Builder()
            .setAudioAttributes(ATTRIBUTES)
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(rate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
            )
            .setBufferSizeInBytes(maxOf(min * 2, 8192))
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        try {
            takeFocus()
            track = t
            // A stop that came while the track was being made.
            if (generation.get() != mine) return false
            t.play()
            // Non-blocking writes, so a stop never waits behind a full buffer.
            var at = 0
            while (at < frames) {
                if (generation.get() != mine) return false
                val n = t.write(shorts, at, frames - at, AudioTrack.WRITE_NON_BLOCKING)
                if (n < 0) throw IllegalStateException("write $n")
                if (n == 0) Thread.sleep(5) else at += n
            }
            // Written is not played: wait until the head has passed the end (with a margin for a head that does not move).
            val deadline = System.currentTimeMillis() + frames * 1000L / rate + 2000L
            while (t.playbackHeadPosition < frames) {
                if (generation.get() != mine) return false
                if (System.currentTimeMillis() > deadline) break
                Thread.sleep(10)
            }
            return generation.get() == mine
        } finally {
            if (track === t) track = null
            try {
                t.pause()
                t.flush()
            } catch (_: Exception) {
            }
            t.release()
        }
    }

    private fun stopNow() {
        generation.incrementAndGet()
        val t = track
        if (t != null) {
            try {
                t.pause()
                t.flush()
            } catch (_: Exception) {
            }
        }
    }

    private fun takeFocus() {
        val am = context?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        synchronized(focusLock) {
            if (focus != null) return
            val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                .setAudioAttributes(ATTRIBUTES)
                .setOnAudioFocusChangeListener { /* the phone's own voice ignores changes too */ }
                .build()
            // The prompt plays whether or not the focus was granted, as the phone's voice does.
            if (am.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) focus = request
        }
    }

    private fun releaseFocus() {
        val am = context?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        synchronized(focusLock) {
            val request = focus ?: return
            am.abandonAudioFocusRequest(request)
            focus = null
        }
    }

    companion object {
        const val CHANNEL = "co.cache.cache_voice/player"
        private const val TAG = "CacheVoice"

        val ATTRIBUTES: AudioAttributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
    }
}
