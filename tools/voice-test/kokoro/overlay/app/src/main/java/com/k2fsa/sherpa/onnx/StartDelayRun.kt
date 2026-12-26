package com.k2fsa.sherpa.onnx

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.SystemClock
import org.json.JSONObject
import java.io.PrintWriter
import java.util.Locale
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue

internal const val START_DELAY_FIELDS = "session,arm,threads,phrase,mode,pass,phase,cold_index,row_type,piece,pieces," +
    "words,build_ms,audio_ms,first_audio_ms,lead_silence_ms,trail_silence_ms,gap_count,gap_total_ms,max_gap_ms," +
    "wait_ms,bg_build_ms,bg_overlap_ms,player_underruns,rtf,callbacks,bg_running"

private const val DEFAULT_PHRASES = "digits,kuna,overland,emerald-meridian,eagle,idaho-city," +
    "nav-main-street,nav-interstate-84,nav-roundabout,nav-turn-right,nav-arrived,nav-us-20"

private fun nowNs() = SystemClock.elapsedRealtimeNanos()
private fun ms(ns: Long) = ns / 1_000_000.0
private fun f(value: Double) = String.format(Locale.ROOT, "%.3f", value)

/**
 * Plays PCM through a real AudioTrack at track volume 0 (silent, no device setting changed) so that
 * underruns are real. Audio is queued without blocking and written by a feeder thread.
 */
internal class SilentPlayer(private val rate: Int) {
    private val queue = LinkedBlockingQueue<Any>()
    private val stopToken = Any()
    private val track: AudioTrack
    @Volatile private var queuedFrames = 0L
    @Volatile private var writtenFrames = 0L
    @Volatile private var baseline = -1
    @Volatile private var baselinePending = false
    private val feeder: Thread

    init {
        val bytes = maxOf(
            AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_FLOAT),
            rate, // 250 ms of 32-bit float mono
        )
        track = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build(),
            )
            .setAudioFormat(
                AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
                    .setSampleRate(rate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build(),
            )
            .setBufferSizeInBytes(bytes)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        check(track.state == AudioTrack.STATE_INITIALIZED) { "AudioTrack did not initialise" }
        track.setVolume(0f)
        track.play()
        feeder = Thread({ feed() }, "silent-player")
        feeder.start()
    }

    private fun feed() {
        while (true) {
            val item = queue.take()
            if (item === stopToken) return
            val samples = item as FloatArray
            var offset = 0
            while (offset < samples.size) {
                val n = track.write(samples, offset, samples.size - offset, AudioTrack.WRITE_BLOCKING)
                if (n < 0) return
                offset += n
            }
            writtenFrames += samples.size
            if (baselinePending) {
                baseline = track.underrunCount
                baselinePending = false
            }
        }
    }

    /** Call before the first enqueue of a prompt. The underrun count is zeroed after its first write. */
    fun begin() {
        baseline = -1
        baselinePending = true
    }

    fun enqueue(samples: FloatArray) {
        if (samples.isEmpty()) return
        queuedFrames += samples.size
        queue.put(samples)
    }

    /**
     * Waits until the queued audio has played and returns the underruns since [begin]. The count is read
     * 100 ms before the end, so the normal run-dry at the end of the audio is not counted. Returns -1 if
     * it could not be measured.
     */
    fun endAndCount(): Int {
        val deadline = SystemClock.elapsedRealtime() + 60_000
        var count = -2
        while (SystemClock.elapsedRealtime() < deadline) {
            val head = track.playbackHeadPosition.toLong() and 0xFFFFFFFFL
            val queued = queuedFrames
            if (writtenFrames >= queued) {
                if (count == -2 && head >= queued - rate / 10) {
                    count = if (baseline >= 0) track.underrunCount - baseline else -1
                }
                if (head >= queued - rate / 50) break
            }
            Thread.sleep(5)
        }
        return if (count == -2) -1 else count
    }

    fun release() {
        queue.put(stopToken)
        feeder.join(2000)
        try {
            track.stop()
        } catch (_: IllegalStateException) {
        }
        track.release()
    }
}

private class Built(val audio: FloatArray, val chunks: List<PcmChunk>, val startNs: Long, val endNs: Long)

private fun build(tts: OfflineTts, text: String, sid: Int, sink: ((Long, FloatArray) -> Unit)?): Built {
    val chunks = ArrayList<PcmChunk>()
    var delivered = 0
    val config = GenerationConfig(sid = sid, speed = 1.0f, silenceScale = 1.0f, phonemeCodepoints = null)
    val start = nowNs()
    val audio = tts.generateWithConfigAndCallback(text, config) { samples ->
        val at = nowNs()
        if (samples.isNotEmpty()) {
            chunks.add(PcmChunk(at, samples.size))
            delivered += samples.size
            sink?.invoke(at, samples.copyOf())
        }
        1
    }
    val end = nowNs()
    val pcm = audio.samples
    check(pcm.isNotEmpty() && pcm.all(Float::isFinite)) { "The engine returned missing or non-finite PCM for: $text" }
    check(delivered <= pcm.size) { "Callback frames exceeded returned PCM frames" }
    if (sink != null && delivered < pcm.size) sink(end, pcm.copyOfRange(delivered, pcm.size))
    return Built(pcm, chunks, start, end)
}

private class Row(
    val session: String, val threads: Int, val phrase: String, val mode: String, val pass: Int, val coldIndex: Int,
) {
    fun line(
        type: String, piece: Int = 0, pieces: Int = 1, words: Int = 0, buildMs: Double = 0.0, audioMs: Double = 0.0,
        firstAudioMs: Double = -1.0, edges: EdgeSilence? = null, gapCount: Int = 0, gapTotalMs: Double = 0.0,
        maxGapMs: Double = 0.0, waitMs: Double = -1.0, bgBuildMs: Double = -1.0, bgOverlapMs: Double = -1.0,
        underruns: Int = -2, callbacks: Int = 0, bgRunning: Int = -1,
    ): String {
        val rtf = if (audioMs > 0) buildMs / audioMs else 0.0
        return listOf(
            session, "kokoro-v1-fp32", threads, phrase, mode, pass, if (pass == 0) "cold" else "warm", coldIndex,
            type, piece, pieces, words, f(buildMs), f(audioMs), f(firstAudioMs),
            edges?.let { f(it.leadMs) } ?: "", edges?.let { f(it.trailMs) } ?: "",
            gapCount, f(gapTotalMs), f(maxGapMs), f(waitMs), f(bgBuildMs), f(bgOverlapMs), underruns, f(rtf), callbacks, bgRunning,
        ).joinToString(",")
    }
}

/** The start delay timing session: mode is whole, pieces or prepare. Kokoro v1.0 fp32, speaker af_heart. */
internal fun runStartDelay(
    id: String, mode: String, threads: Int, coldIndex: Int, warmPasses: Int, phraseList: String?,
    config: OfflineTtsConfig, sid: Int, fixtures: JSONObject, csv: PrintWriter, log: (String) -> Unit,
) {
    require(mode in listOf("whole", "pieces", "prepare")) { "Unknown mode $mode" }
    require(warmPasses in 0..10)
    val phrases = fixtures.getJSONObject("phrases")
    val ids = (phraseList ?: DEFAULT_PHRASES).split(',').filter { it.isNotBlank() }
    require(ids.isNotEmpty())
    val texts = ids.associateWith { phraseId ->
        phrases.getJSONObject(phraseId).getJSONObject("kokoro_v1").getString("text")
    }
    log("start_delay id=$id mode=$mode threads=$threads warm_passes=$warmPasses phrases=${ids.joinToString("|")}")
    log("load_start id=$id")
    val loadBegin = nowNs()
    val tts = OfflineTts(config = config)
    var player: SilentPlayer? = null
    val background = Executors.newSingleThreadExecutor()
    try {
        val rate = tts.sampleRate()
        check(rate == 24000) { "Expected 24000 Hz, got $rate" }
        check(tts.numSpeakers() > sid) { "Selected speaker is missing" }
        log("load_end id=$id load_ms=${f(ms(nowNs() - loadBegin))} sample_rate=$rate")
        if (mode != "whole") player = SilentPlayer(rate)
        for (pass in 0..warmPasses) {
            log("pass_start id=$id pass=$pass")
            if (mode == "prepare") {
                runPreparePass(id, threads, coldIndex, pass, ids, texts, tts, sid, rate, player!!, background, csv, log)
            } else {
                for (phrase in ids) {
                    val row = Row(id, threads, phrase, mode, pass, coldIndex)
                    val text = texts.getValue(phrase)
                    if (mode == "whole") runWhole(row, text, tts, sid, rate, csv)
                    else runPieces(row, text, tts, sid, rate, player!!, csv)
                    csv.flush()
                    check(!csv.checkError()) { "Could not write CSV" }
                    log("prompt_done id=$id pass=$pass phrase=$phrase")
                }
            }
        }
    } finally {
        background.shutdownNow()
        player?.release()
        tts.release()
    }
}

private fun runWhole(row: Row, text: String, tts: OfflineTts, sid: Int, rate: Int, csv: PrintWriter) {
    val request = nowNs()
    val built = build(tts, text, sid, null)
    val delivery = PcmDelivery.measure(built.chunks, built.endNs, built.audio.size, rate)
    val audioMs = built.audio.size * 1000.0 / rate
    csv.println(row.line(
        "prompt", words = PieceSplitter.wordCount(text), buildMs = ms(built.endNs - built.startNs), audioMs = audioMs,
        firstAudioMs = ms(delivery.firstNs - request), edges = SilenceMeasure.edges(built.audio, rate),
        gapCount = delivery.gapsNs.size, gapTotalMs = ms(delivery.gapsNs.sum()),
        maxGapMs = ms(delivery.gapsNs.maxOrNull() ?: 0L), callbacks = built.chunks.size,
    ))
}

private fun runPieces(row: Row, text: String, tts: OfflineTts, sid: Int, rate: Int, player: SilentPlayer, csv: PrintWriter) {
    val pieces = PieceSplitter.split(text)
    check(pieces.isNotEmpty()) { "No pieces for: $text" }
    val ledger = PlaybackLedger(rate)
    player.begin()
    val request = nowNs()
    var totalBuild = 0L
    var totalFrames = 0
    var callbacks = 0
    var firstEdges: EdgeSilence? = null
    var lastEdges: EdgeSilence? = null
    pieces.forEachIndexed { index, piece ->
        val built = build(tts, piece, sid) { at, samples ->
            ledger.add(at, samples.size)
            player.enqueue(samples)
        }
        val edges = SilenceMeasure.edges(built.audio, rate)
        if (index == 0) firstEdges = edges
        lastEdges = edges
        totalBuild += built.endNs - built.startNs
        totalFrames += built.audio.size
        callbacks += built.chunks.size
        csv.println(row.line(
            "piece", piece = index + 1, pieces = pieces.size, words = PieceSplitter.wordCount(piece),
            buildMs = ms(built.endNs - built.startNs), audioMs = built.audio.size * 1000.0 / rate,
            firstAudioMs = ms(built.endNs - request), edges = edges, callbacks = built.chunks.size,
        ))
    }
    val underruns = player.endAndCount()
    val joined = EdgeSilence(firstEdges!!.leadMs, lastEdges!!.trailMs)
    csv.println(row.line(
        "prompt", pieces = pieces.size, words = PieceSplitter.wordCount(text), buildMs = ms(totalBuild),
        audioMs = totalFrames * 1000.0 / rate, firstAudioMs = ms(ledger.firstNs - request), edges = joined,
        gapCount = ledger.gapCount, gapTotalMs = ms(ledger.gapTotalNs), maxGapMs = ms(ledger.maxGapNs),
        underruns = underruns, callbacks = callbacks,
    ))
}

private class Background(val built: Built, val startNs: Long, val endNs: Long)

private fun runPreparePass(
    id: String, threads: Int, coldIndex: Int, pass: Int, ids: List<String>, texts: Map<String, String>,
    tts: OfflineTts, sid: Int, rate: Int, player: SilentPlayer, background: java.util.concurrent.ExecutorService,
    csv: PrintWriter, log: (String) -> Unit,
) {
    fun rowFor(phrase: String) = Row(id, threads, phrase, "prepare", pass, coldIndex)
    fun startBuild(phrase: String) = background.submit(Callable {
        val start = nowNs()
        val built = build(tts, texts.getValue(phrase), sid, null)
        Background(built, start, nowNs())
    })

    // The first prompt of a pass has nothing ahead of it: it is built on request, like the whole arm.
    val leadRequest = nowNs()
    var current = build(tts, texts.getValue(ids[0]), sid, null)
    var currentFirstAudioMs = ms(nowNs() - leadRequest)
    var currentBg: Background? = null
    var requestNs = leadRequest
    var previousWindow = 0L to 0L
    for (index in ids.indices) {
        val phrase = ids[index]
        val row = rowFor(phrase)
        val bg = currentBg
        player.begin()
        player.enqueue(current.audio)
        val playStart = nowNs()
        val edges = SilenceMeasure.edges(current.audio, rate)
        val audioMs = current.audio.size * 1000.0 / rate
        if (bg == null) {
            csv.println(row.line(
                "lead", words = PieceSplitter.wordCount(texts.getValue(phrase)), buildMs = ms(current.endNs - current.startNs),
                audioMs = audioMs, firstAudioMs = currentFirstAudioMs, edges = edges, callbacks = current.chunks.size,
            ))
        } else {
            val firstAudioMs = ms(playStart - requestNs)
            val overlap = maxOf(0L, minOf(bg.endNs, previousWindow.second) - maxOf(bg.startNs, previousWindow.first))
            csv.println(row.line(
                "prepared", words = PieceSplitter.wordCount(texts.getValue(phrase)), buildMs = ms(bg.endNs - bg.startNs),
                audioMs = audioMs, firstAudioMs = firstAudioMs, edges = edges,
                waitMs = maxOf(0.0, ms(bg.endNs - requestNs)), bgBuildMs = ms(bg.endNs - bg.startNs),
                bgOverlapMs = ms(overlap), callbacks = current.chunks.size,
            ))
        }
        val next = if (index + 1 < ids.size) startBuild(ids[index + 1]) else null
        val underruns = player.endAndCount()
        val playEnd = nowNs()
        csv.println(row.line(
            "playback", words = PieceSplitter.wordCount(texts.getValue(phrase)), audioMs = audioMs,
            underruns = underruns, bgRunning = if (next != null) 1 else 0,
        ))
        csv.flush()
        check(!csv.checkError()) { "Could not write CSV" }
        log("prompt_done id=$id pass=$pass phrase=$phrase underruns=$underruns")
        if (next == null) break
        requestNs = playEnd
        previousWindow = playStart to playEnd
        val ready = next.get()
        currentBg = ready
        current = ready.built
        currentFirstAudioMs = 0.0
    }
}
