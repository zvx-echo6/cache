package com.happylittlellc.cache

import android.content.Context
import android.media.AudioAttributes
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/** The navigation voice on the shared engine, including car sessions without an activity. */
internal class GuidanceSpeech(messenger: BinaryMessenger, context: Context) {
    private val channel = MethodChannel(messenger, "co.cache/guidance_speech")
    private val main = Handler(Looper.getMainLooper())
    private var voice: TextToSpeech? = null

    private val listener = object : UtteranceProgressListener() {
        override fun onStart(id: String) = send("start", id)
        override fun onDone(id: String) = send("complete", id)
        override fun onStop(id: String, interrupted: Boolean) = send("cancel", id)
        @Deprecated("Called by older Android speech engines")
        override fun onError(id: String) = send("error", id)
        override fun onError(id: String, errorCode: Int) = send("error", id)
    }

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "prepare" -> {
                    if (voice != null) {
                        result.success(null)
                    } else {
                        voice = TextToSpeech(context.applicationContext) { status ->
                            main.post {
                                if (status == TextToSpeech.SUCCESS) {
                                    voice?.apply {
                                        language = Locale.US
                                        setSpeechRate(1f)
                                        setAudioAttributes(
                                            AudioAttributes.Builder()
                                                .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
                                                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                                                .build()
                                        )
                                        setOnUtteranceProgressListener(listener)
                                    }
                                } else {
                                    voice?.shutdown()
                                    voice = null
                                }
                                result.success(null)
                            }
                        }
                    }
                }
                "speak" -> {
                    val id = call.argument<String>("id")
                    val text = call.argument<String>("text")
                    val accepted = id != null && text != null &&
                        voice?.speak(text, TextToSpeech.QUEUE_ADD, null, id) == TextToSpeech.SUCCESS
                    result.success(accepted)
                }
                "stop" -> {
                    voice?.stop()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun send(event: String, id: String) {
        main.post { channel.invokeMethod(event, id) }
    }
}
