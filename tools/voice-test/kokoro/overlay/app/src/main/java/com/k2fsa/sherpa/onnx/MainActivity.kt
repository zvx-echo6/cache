// Adapted from the sherpa-onnx Android TTS example timing overlay (Apache-2.0).
package com.k2fsa.sherpa.onnx

import android.app.Activity
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Debug
import android.os.Process
import android.os.SystemClock
import android.util.Log
import android.view.WindowManager
import android.widget.TextView
import org.json.JSONObject
import java.io.File
import java.io.PrintWriter
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

private const val TAG = "PocketTiming"
private const val ENGINE = "2.0.4"
private const val SAMPLE_MS = 25L
private const val CSV_FIELDS = "session,arm,threads,phrase,phase,repeat,cold_index,pid,process_start_elapsed_ms,sid," +
    "input_mode,app_to_ready_ms,load_ms,input_setup_ms,first_chunk_ms,first_pcm_source,gen_ms," +
    "rtf,chunks,callback_frames,delivery,samples,sample_rate,audio_ms,gaps,max_gap_ms,total_gap_ms," +
    "vmrss_before_load_kib,vmhwm_before_load_kib,vmrss_before_kib,vmhwm_before_kib," +
    "vmrss_peak_kib,vmhwm_peak_kib,mem_during_samples,wav_sha256"

class MainActivity : Activity() {
    private val worker = Executors.newSingleThreadExecutor()
    private lateinit var status: TextView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        status = TextView(this).apply { text = "Voice timing" }
        setContentView(status)
        if (savedInstanceState == null) startSession(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        Log.w(TAG, "Use a fresh process for each timing session")
    }

    override fun onDestroy() {
        worker.shutdown()
        super.onDestroy()
    }

    private fun startSession(request: Intent) {
        val id = request.getStringExtra("session") ?: return
        if (!sessionIdPattern.matches(id)) return
        worker.execute {
            var success = false
            try {
                val results = File(timingRoot(), "results")
                check(results.isDirectory || results.mkdirs())
                val logFile = File(results, "$id.log")
                val csvFile = File(results, "$id.csv")
                check(logFile.createNewFile() && csvFile.createNewFile()) { "Session ID already exists: $id" }
                PrintWriter(logFile, Charsets.UTF_8.name()).use { log ->
                    try {
                        PrintWriter(csvFile, Charsets.UTF_8.name()).use { csv ->
                            csv.println(if (request.hasExtra("mode")) START_DELAY_FIELDS else CSV_FIELDS)
                            runSession(request, id, csv, log)
                            check(!csv.checkError()) { "Could not write CSV" }
                        }
                        check(!log.checkError()) { "Could not write log" }
                        success = true
                    } catch (error: Exception) {
                        error.printStackTrace(log)
                        throw error
                    }
                }
            } catch (error: Throwable) {
                Log.e(TAG, "session_error id=$id", error)
            } finally {
                val result = if (success) "ok" else "error"
                Log.i(TAG, "session_done id=$id status=$result")
                runOnUiThread { status.text = "Voice timing • $result" }
            }
        }
    }

    private fun runSession(request: Intent, id: String, csv: PrintWriter, log: PrintWriter) {
        request.getStringExtra("mode")?.let { mode ->
            // Start delay arms (whole, pieces, prepare): Kokoro v1.0 fp32 only.
            val startArm = Arm.entries.single { it.key == request.getStringExtra("arm") }
            val startThreads = request.getIntExtra("threads", 4)
            require(startArm == Arm.V1_FP32 && startThreads in listOf(1, 2, 4))
            val models = File(timingRoot(), "models")
            runStartDelay(
                id, mode, startThreads, request.getIntExtra("cold_index", 1), request.getIntExtra("warm_passes", 3),
                request.getStringExtra("phrases"), startArm.config(models, startThreads), startArm.sid,
                JSONObject(File(models, "fixtures.json").readText()), csv, log::event,
            )
            return
        }
        val arm = Arm.entries.single { it.key == request.getStringExtra("arm") }
        val threads = request.getIntExtra("threads", 2)
        val runs = request.getIntExtra("runs", 20)
        val coldIndex = request.getIntExtra("cold_index", 1)
        val releaseSamples = request.getBooleanExtra("release_samples", false)
        require(threads in listOf(1, 2, 4) && runs in 0..20 && coldIndex in 1..5)
        require(!request.getBooleanExtra("play", false)) { "Timing runs use PCM without playback" }

        val models = File(timingRoot(), "models")
        val fixtures = JSONObject(File(models, "fixtures.json").readText())
        val phrases = fixtures.getJSONObject("phrases")
        val requestedText = request.getStringExtra("text")
        val phrase = request.getStringExtra("phrase") ?: phrases.keys().asSequence().firstOrNull {
            phrases.getJSONObject(it).getString("text") == requestedText
        }
        val fixture = phrases.getJSONObject(requireNotNull(phrase) { "Supply a fixture phrase or exact text" })
        require(requestedText == null || requestedText == fixture.getString("text"))
        val frontend = arm.frontend?.let(fixture::getJSONObject)
        val inputMode = if (frontend == null) "piper_named_ipa" else "kokoro_name_lexicon"
        val processStartMs = Process.getStartElapsedRealtime()
        log.event("app_start id=$id pid=${Process.myPid()} process_start_elapsed_ms=$processStartMs " +
            "engine=$ENGINE sdk=${Build.VERSION.SDK_INT} model=${Build.MODEL} arm=${arm.key} " +
            "threads=$threads sid=${arm.sid} speaker=${arm.speaker} speed=1.0 " +
            "length_scale=${arm.lengthScale} silence_scale=1.0 " +
            "phrase=$phrase runs=$runs cold_index=$coldIndex input_mode=$inputMode " +
            "file_cache=ordinary_os_cache")
        log.event("inputs original=${JSONObject.quote(fixture.getString("text"))} " +
            "english_numbers=${fixture.getJSONArray("english_numbers")} " +
            "submitted=${frontend ?: fixture.getJSONArray("joe_sentences")} " +
            "carrier_additions=${arm.frontend?.let { fixtures.getJSONObject("carrier_additions").getJSONObject(it) }}")
        val beforeLoad = log.memory("before_load")
        val timer = Executors.newSingleThreadScheduledExecutor()
        val wav = File(cacheDir, "timing.wav")
        try {
            val config = arm.config(models, threads)
            log.event("load_start id=$id")
            val loadBegin = now()
            val tts = OfflineTts(config = config)
            try {
                val ready = now()
                val loadMs = milliseconds(ready - loadBegin)
                val appReadyMs = milliseconds(ready - processStartMs * 1_000_000L)
                val sampleRate = tts.sampleRate()
                check(sampleRate == arm.sampleRate) { "Expected ${arm.sampleRate} Hz, got $sampleRate" }
                check(arm.sid == 0 || tts.numSpeakers() > arm.sid) { "Selected speaker is missing" }
                log.event("load_end id=$id load_ms=$loadMs app_to_ready_ms=$appReadyMs sample_rate=$sampleRate")
                log.memory("after_load")
                for (index in 0..runs) {
                    val phase = if (index == 0) "cold" else "warm"
                    val requestStart = now()
                    val submitted = frontend?.getString("text").orEmpty()
                    val generation = GenerationConfig(
                        sid = arm.sid,
                        speed = 1.0f,
                        silenceScale = 1.0f,
                        phonemeCodepoints = if (frontend == null) {
                            val sentences = fixture.getJSONArray("joe_sentences")
                            Array(sentences.length()) { sentences.getString(it).codePoints().toArray() }
                        } else null,
                    )
                    val inputSetupNs = now() - requestStart
                    log.event("gen_start id=$id phase=$phase run=$index phrase=$phrase")
                    val measured = measure(tts, submitted, generation, timer)
                    check(measured.audio.sampleRate == sampleRate)
                    val delivery = measured.delivery
                    val firstMs = milliseconds(inputSetupNs + delivery.firstNs - measured.startNs)
                    val genMs = milliseconds(measured.endNs - measured.startNs)
                    val audioMs = measured.audio.samples.size * 1000.0 / sampleRate
                    val rtf = genMs / audioMs
                    val checksum = wavChecksum(measured.audio, wav)
                    val maxGapMs = milliseconds(delivery.gapsNs.maxOrNull() ?: 0)
                    val totalGapMs = milliseconds(delivery.gapsNs.sum())
                    val peak = measured.memory
                    csv.println(listOf(
                        id, arm.key, threads, phrase, phase, index, coldIndex, Process.myPid(), processStartMs, arm.sid,
                        inputMode, appReadyMs, loadMs, milliseconds(inputSetupNs), firstMs,
                        delivery.firstSource, genMs, rtf, delivery.callbackCount, delivery.callbackFrames,
                        delivery.kind, measured.audio.samples.size, sampleRate, audioMs,
                        delivery.gapsNs.size, maxGapMs, totalGapMs, beforeLoad.rss, beforeLoad.hwm,
                        peak.baseline.rss, peak.baseline.hwm,
                        peak.rss, peak.hwm, peak.duringSamples, checksum,
                    ).joinToString(",") { if (it is Double) format(it) else it.toString() })
                    check(!csv.checkError()) { "Could not flush CSV" }
                    measured.chunks.forEachIndexed { number, chunk ->
                        log.event("chunk id=$id run=$index n=${number + 1} " +
                            "since_start_ms=${format(milliseconds(chunk.atNs - measured.startNs))} samples=${chunk.frames}")
                    }
                    log.event("gen_end id=$id phase=$phase run=$index gen_ms=${format(genMs)} " +
                        "first_chunk_ms=${format(firstMs)} rtf=${format(rtf)} chunks=${delivery.callbackCount} " +
                        "delivery=${delivery.kind} gaps=${delivery.gapsNs.size} " +
                        "vmrss_peak_kib=${peak.rss} vmhwm_peak_kib=${peak.hwm}")
                }
            } finally {
                tts.release()
            }
            val released = now()
            log.memory("unloaded")
            if (releaseSamples) {
                listOf(15, 60).forEach { seconds ->
                    val remainingMs = seconds * 1_000L - (now() - released) / 1_000_000L
                    if (remainingMs > 0) SystemClock.sleep(remainingMs)
                    log.memory("unloaded_plus_${seconds}s")
                }
            }
        } finally {
            timer.shutdownNow()
            wav.delete()
        }
    }
}

private enum class Arm(
    val key: String,
    val directory: String,
    val modelFile: String,
    val sampleRate: Int,
    val lengthScale: Float,
    val sid: Int,
    val speaker: String,
    val frontend: String?,
) {
    V1_INT8("kokoro-v1-int8", "kokoro-v1", "model.int8.onnx", 24000, 1.0f, 3, "af_heart", "kokoro_v1"),
    V1_FP32("kokoro-v1-fp32", "kokoro-v1", "model.onnx", 24000, 1.0f, 3, "af_heart", "kokoro_v1"),
    V019_INT8("kokoro-v019-int8", "kokoro", "model.int8.onnx", 24000, 1.0f, 0, "af", "kokoro_v019"),
    V019_FP32("kokoro-v019-fp32", "kokoro", "model.onnx", 24000, 1.0f, 0, "af", "kokoro_v019"),
    JOE("joe-fp32", "joe", "model.onnx", 22050, 1.15f, 0, "joe", null);

    fun config(models: File, threads: Int): OfflineTtsConfig {
        val dir = File(models, directory)
        fun asset(name: String): String = File(dir, name).also {
            check(it.isFile && it.length() > 0) { "Missing model input: $it" }
        }.absolutePath
        val model = OfflineTtsModelConfig(numThreads = threads, provider = "cpu")
        if (this == JOE) {
            model.vits = OfflineTtsVitsModelConfig(
                model = asset(modelFile), tokens = asset("tokens.txt"),
                noiseScale = 0.5f, noiseScaleW = 0.333f, lengthScale = lengthScale,
            )
        } else {
            model.kokoro = OfflineTtsKokoroModelConfig(
                model = asset(modelFile), tokens = asset("tokens.txt"),
                voices = asset("voices.bin"), lexicon = asset("lexicon.txt"),
                lengthScale = lengthScale,
            )
        }
        return OfflineTtsConfig(model = model, ruleFsts = "", maxNumSentences = 1, silenceScale = 1.0f)
    }
}

private data class Reading(val rss: Long, val hwm: Long) {
    companion object {
        fun read(): Reading {
            var rss = 0L
            var hwm = 0L
            File("/proc/self/status").useLines { lines ->
                for (line in lines) {
                    when {
                        line.startsWith("VmRSS:") -> rss = value(line)
                        line.startsWith("VmHWM:") -> hwm = value(line)
                    }
                    if (rss > 0 && hwm > 0) break
                }
            }
            check(rss > 0 && hwm > 0) { "/proc/self/status did not yield RSS and HWM" }
            return Reading(rss, hwm)
        }

        private fun value(line: String) = line.substringAfter(':').trimStart().substringBefore(' ').toLong()
    }
}

private class MemoryPeak(val baseline: Reading) {
    var rss = baseline.rss
        private set
    var hwm = baseline.hwm
        private set
    var duringSamples = 0
        private set
    private var finished = false

    @Synchronized
    fun sample() {
        if (finished) return
        accumulate(Reading.read())
        duringSamples++
    }

    @Synchronized
    fun finish() {
        finished = true
        accumulate(Reading.read())
    }

    private fun accumulate(reading: Reading) {
        rss = maxOf(rss, reading.rss)
        hwm = maxOf(hwm, reading.hwm)
    }
}

private data class Measured(
    val audio: GeneratedAudio,
    val startNs: Long,
    val endNs: Long,
    val chunks: List<PcmChunk>,
    val memory: MemoryPeak,
    val delivery: PcmDelivery,
)

private fun measure(
    tts: OfflineTts, text: String, config: GenerationConfig, timer: ScheduledExecutorService,
): Measured {
    val chunks = mutableListOf<PcmChunk>()
    val peak = MemoryPeak(Reading.read())
    val sampleTask = timer.scheduleAtFixedRate(peak::sample, SAMPLE_MS, SAMPLE_MS, TimeUnit.MILLISECONDS)
    val audio: GeneratedAudio
    val start: Long
    val end: Long
    try {
        start = now()
        audio = tts.generateWithConfigAndCallback(text, config) { samples ->
            val at = now()
            if (samples.isNotEmpty()) chunks.add(PcmChunk(at, samples.size))
            1
        }
        end = now()
    } finally {
        if (!sampleTask.cancel(false) && !sampleTask.isCancelled) sampleTask.get()
        peak.finish()
    }
    check(audio.sampleRate > 0 && audio.samples.isNotEmpty() && audio.samples.all(Float::isFinite)) {
        "The engine returned missing or non-finite PCM"
    }
    val pcm = PcmDelivery.measure(chunks, end, audio.samples.size, audio.sampleRate)
    return Measured(audio, start, end, chunks, peak, pcm)
}

private fun wavChecksum(audio: GeneratedAudio, file: File): String {
    check(audio.save(file.absolutePath)) { "Could not save WAV for checksum" }
    val digest = MessageDigest.getInstance("SHA-256")
    file.inputStream().use { input ->
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            digest.update(buffer, 0, count)
        }
    }
    return digest.digest().joinToString("") { "%02x".format(Locale.ROOT, it.toInt() and 0xff) }
}

private fun PrintWriter.event(message: String) {
    println("wall_ms=${System.currentTimeMillis()} $message")
    flush()
    if (message.startsWith("load_end") || message.startsWith("gen_end")) Log.i(TAG, message)
}

private fun PrintWriter.memory(point: String): Reading {
    val proc = Reading.read()
    event("mem point=$point vmrss_kib=${proc.rss} vmhwm_kib=${proc.hwm} " +
        "pss_kib=${Debug.getPss()} native_heap_kib=${Debug.getNativeHeapAllocatedSize() / 1024}")
    return proc
}

private fun now() = SystemClock.elapsedRealtimeNanos()
private fun milliseconds(nanoseconds: Long) = nanoseconds / 1_000_000.0
private fun format(value: Double) = String.format(Locale.ROOT, "%.6f", value)
