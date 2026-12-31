package com.happylittlellc.cache.litert

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import com.google.ai.edge.litertlm.Backend
import com.google.ai.edge.litertlm.Content
import com.google.ai.edge.litertlm.Conversation
import com.google.ai.edge.litertlm.ConversationConfig
import com.google.ai.edge.litertlm.Engine
import com.google.ai.edge.litertlm.EngineConfig
import com.google.ai.edge.litertlm.InputData
import com.google.ai.edge.litertlm.Message
import com.google.ai.edge.litertlm.MessageCallback
import com.google.ai.edge.litertlm.ResponseCallback
import com.google.ai.edge.litertlm.SamplerConfig
import com.google.ai.edge.litertlm.Session
import com.google.ai.edge.litertlm.SessionConfig
import com.google.ai.edge.litertlm.SuppressTokensConfig
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.CancellationException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors

/**
 * The LiteRT-LM chat engine (this source set is compiled unless the build has -PcacheLiteRt=false). Dart renders the prompt and
 * parses the output (app/lib/litert/); this only prefills text, decodes it and streams the chunks back. MainActivity finds this
 * class by name (reflection), so the main source set compiles without it.
 *
 * Channels (the contract in app/lib/litert/litert_runtime.dart; every offset is a UTF-16 String index):
 * - MethodChannel "cache/litert": load, generate, generateBanned, warm, cancel, stop, unload.
 * - EventChannel "cache/litert/stream": {id, chunk}, {id, done: true, ...}, {id, error, code?}.
 *
 * One worker thread runs load, generate, warm and unload in order, so a question queues behind a warm. cancel and stop act at
 * once from the platform thread: they drop queued work and call cancelProcess on the running session.
 *
 * Prefix reuse ([CheckpointCache]): a checkpoint is a Session clone that holds exactly one text in its KV cache. A request clones
 * the longest checkpoint that starts its head, prefills the difference, checkpoints the head, then streams the tail from the clone
 * (the stream call cannot decode from empty input, so the tail is never empty).
 * Held: one checkpoint clone, because each held clone keeps its own copy of the KV cache once the live session moves on (about
 * 0.27 GB at 8K, estimated). warm prefills the prompt-start prefix into that same slot, so the first question reuses the system
 * prompt; after that each head replaces it. With the leading </think> fixed, each round's head extends the previous one, so one
 * checkpoint keeps the reuse. A miss (a compaction crossing, a new conversation) has no fallback to the system prompt: the whole
 * prompt is read. A warm for a new chat (fresh) counts only the prefix itself as held, so it replaces the previous chat's
 * checkpoint. A warm with chat set reads the chat's compacted history after an answer; its entry is a chat one. A side question (generate with checkpoint false) reuses the checkpoint but does not take one.
 *
 * The backend (cpu or gpu) comes with each load from Dart (AppState.liteRtBackend); without one it is cpu.
 */
object LiteRtBridge {
    private const val TAG = "CacheLiteRt"
    private const val MAX_UNPINNED_CHECKPOINTS = 1

    // Gemma's recommended nucleus settings, used when a request gives only a temperature.
    private const val TOP_K = 64
    private const val TOP_P = 0.95

    // Renders the one user message as its own text, nothing added (the content arrives as a list of parts).
    private const val PASS_THROUGH_TEMPLATE = "{% for p in messages[0]['content'] %}{{ p['text'] }}{% endfor %}"

    private val worker = Executors.newSingleThreadExecutor { r -> Thread(r, "CacheLiteRt").apply { isDaemon = true } }
    private val main = Handler(Looper.getMainLooper())

    @Volatile private var sink: EventChannel.EventSink? = null
    private var engine: Engine? = null
    private var backendName = "cpu"
    private val checkpoints = CheckpointCache<Session>(MAX_UNPINNED_CHECKPOINTS) { closeQuietly(it) }
    private var registered: BinaryMessenger? = null

    // Request bookkeeping. lock guards the four fields below it.
    private val lock = Any()
    private val queuedGenerates = LinkedHashSet<Int>()
    private val queuedWarms = LinkedHashMap<Int, MethodChannel.Result>()
    private var runningId = -1
    private var working: Session? = null
    private var workingConversation: Conversation? = null

    @Volatile private var runCancelled = false

    /** Called by MainActivity when the Flutter engine is configured. */
    @JvmStatic
    fun register(context: Context, messenger: BinaryMessenger) {
        if (registered === messenger) return
        registered = messenger
        MethodChannel(messenger, "cache/litert").setMethodCallHandler { call, result ->
            when (call.method) {
                "load" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.error("bad_args", "no path", null)
                    } else {
                        val maxNum = call.argument<Int>("maxNumTokens") ?: 8192
                        val cacheDir = call.argument<String>("cacheDir")
                        val backend = call.argument<String>("backend") ?: "cpu"
                        worker.execute { load(path, backend, maxNum, cacheDir, result) }
                    }
                }
                "generate" -> {
                    val id = call.argument<Int>("id")
                    val prompt = call.argument<String>("prompt")
                    if (id == null || prompt == null) {
                        result.error("bad_args", "no id or prompt", null)
                    } else {
                        val split = call.argument<Int>("split") ?: 0
                        val maxTokens = call.argument<Int>("maxTokens")
                        val temperature = call.argument<Double>("temperature")
                        val checkpoint = call.argument<Boolean>("checkpoint") ?: true
                        synchronized(lock) { queuedGenerates.add(id) }
                        worker.execute { runGenerate(id, prompt, split, maxTokens, temperature, checkpoint) }
                        result.success(null)
                    }
                }
                "generateBanned" -> {
                    val id = call.argument<Int>("id")
                    val prompt = call.argument<String>("prompt")
                    val banIds = call.argument<List<Int>>("banIds")
                    if (id == null || prompt == null || banIds == null) {
                        result.error("bad_args", "no id, prompt or banIds", null)
                    } else {
                        val maxTokens = call.argument<Int>("maxTokens")
                        val temperature = call.argument<Double>("temperature")
                        synchronized(lock) { queuedGenerates.add(id) }
                        worker.execute { runBanned(id, prompt, banIds, maxTokens, temperature) }
                        result.success(null)
                    }
                }
                "warm" -> {
                    val id = call.argument<Int>("id")
                    val prefix = call.argument<String>("prefix")
                    if (id == null || prefix == null) {
                        result.error("bad_args", "no id or prefix", null)
                    } else {
                        val temperature = call.argument<Double>("temperature")
                        val checkOnly = call.argument<Boolean>("checkOnly") ?: false
                        val fresh = call.argument<Boolean>("fresh") ?: false
                        val chat = call.argument<Boolean>("chat") ?: false
                        synchronized(lock) { queuedWarms[id] = result }
                        worker.execute { runWarm(id, prefix, temperature, checkOnly, fresh, chat) }
                    }
                }
                "cancel" -> {
                    val id = call.argument<Int>("id")
                    if (id != null) cancel(id)
                    result.success(null)
                }
                "stop" -> {
                    stopAll()
                    result.success(null)
                }
                "unload" -> worker.execute {
                    unload()
                    main.post { result.success(null) }
                }
                else -> result.notImplemented()
            }
        }
        EventChannel(messenger, "cache/litert/stream").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                sink = events
            }

            override fun onCancel(arguments: Any?) {
                sink = null
            }
        })
    }

    /** A short line of the bridge's own: to logcat, and to Dart for the app log. */
    private fun note(line: String) {
        Log.i(TAG, line)
        emit(mapOf("log" to line, "level" to "info"))
    }

    private fun warn(line: String, t: Throwable? = null) {
        if (t == null) Log.e(TAG, line) else Log.e(TAG, line, t)
        emit(mapOf("log" to line, "level" to "warning"))
    }

    private fun emit(event: Map<String, Any?>) {
        main.post { sink?.success(event) }
    }

    private fun emitDone(id: Int, prefillMs: Long, firstTokenMs: Long, totalMs: Long, reusedChars: Int, checkpoint: String, chunks: Int, cancelled: Boolean, contextCut: Boolean) {
        val m = mutableMapOf<String, Any?>(
            "id" to id, "done" to true, "prefillMs" to prefillMs, "firstTokenMs" to firstTokenMs, "totalMs" to totalMs,
            "reusedChars" to reusedChars, "checkpoint" to checkpoint, "chunks" to chunks,
        )
        if (cancelled) m["cancelled"] = true
        if (contextCut) m["contextCut"] = true
        emit(m)
    }

    private fun reply(result: MethodChannel.Result, value: Any?) {
        main.post { result.success(value) }
    }

    // ---- load / unload (on the worker) ----

    private fun load(path: String, backendChoice: String, maxNum: Int, cacheDir: String?, result: MethodChannel.Result) {
        try {
            unload()
            val t0 = SystemClock.elapsedRealtime()
            // Step lines for a GPU load: one that never returns shows how far it got.
            fun step(line: String) {
                if (backendChoice == "gpu") note("gpu load: $line atMs=${SystemClock.elapsedRealtime() - t0}")
            }
            val backend = if (backendChoice == "gpu") Backend.GPU() else Backend.CPU()
            step("Engine create start backend=GPU cacheDir=${cacheDir ?: "none"}")
            val e = Engine(EngineConfig(modelPath = path, backend = backend, maxNumTokens = maxNum, cacheDir = cacheDir))
            step("Engine created, initialize start")
            e.initialize()
            step("Engine initialized")
            engine = e
            backendName = if (backendChoice == "gpu") "gpu" else "cpu"
            val ms = SystemClock.elapsedRealtime() - t0
            note("load backend=$backendName maxNumTokens=$maxNum cacheDir=${cacheDir != null} loadMs=$ms")
            Log.i(TAG, "load path=$path")
            main.post { result.success(mapOf("backend" to backendName, "loadMs" to ms)) }
        } catch (t: Throwable) {
            warn("load failed: $t", t)
            main.post { result.error("load_failed", t.message ?: t.toString(), null) }
        }
    }

    private fun unload() {
        checkpoints.clear()
        engine?.let {
            try {
                it.close()
            } catch (t: Throwable) {
                warn("engine close failed: $t")
            }
        }
        engine = null
    }

    private fun closeQuietly(s: Session) {
        try {
            if (s.isAlive) s.close()
        } catch (t: Throwable) {
            warn("session close failed: $t")
        }
    }

    // ---- cancel / stop (on the platform thread) ----

    private fun cancel(id: Int) {
        var session: Session? = null
        var conversation: Conversation? = null
        var dropGenerate = false
        var dropWarm: MethodChannel.Result? = null
        synchronized(lock) {
            if (runningId == id) {
                runCancelled = true
                session = working
                conversation = workingConversation
            } else if (queuedGenerates.remove(id)) {
                dropGenerate = true
            } else {
                dropWarm = queuedWarms.remove(id)
            }
        }
        if (dropGenerate) emitDone(id, 0, -1, 0, 0, "none", 0, cancelled = true, contextCut = false)
        dropWarm?.let { reply(it, mapOf("outcome" to "stopped")) }
        cancelProcess(session)
        cancelConversation(conversation)
    }

    private fun stopAll() {
        var session: Session? = null
        var conversation: Conversation? = null
        val generates: List<Int>
        val warms: List<MethodChannel.Result>
        synchronized(lock) {
            generates = queuedGenerates.toList()
            queuedGenerates.clear()
            warms = queuedWarms.values.toList()
            queuedWarms.clear()
            if (runningId != -1) {
                runCancelled = true
                session = working
                conversation = workingConversation
            }
        }
        for (id in generates) emitDone(id, 0, -1, 0, 0, "none", 0, cancelled = true, contextCut = false)
        for (r in warms) reply(r, mapOf("outcome" to "stopped"))
        cancelProcess(session)
        cancelConversation(conversation)
    }

    private fun cancelConversation(c: Conversation?) {
        if (c == null) return
        try {
            c.cancelProcess()
        } catch (t: Throwable) {
            warn("cancel failed: $t")
        }
    }

    private fun cancelProcess(s: Session?) {
        if (s == null) return
        try {
            s.cancelProcess()
        } catch (t: Throwable) {
            warn("cancel failed: $t")
        }
    }

    // ---- helpers (worker) ----

    // null: the model's own sampling. 0 (or less): greedy. Otherwise the temperature with Gemma's top-k and top-p.
    private fun samplerFor(temperature: Double?): SamplerConfig? = when {
        temperature == null -> null
        temperature <= 0.0 -> SamplerConfig(topK = 1, topP = 1.0, temperature = 0.0)
        else -> SamplerConfig(topK = TOP_K, topP = TOP_P, temperature = temperature)
    }

    private fun newSession(e: Engine, temperature: Double?): Session = e.createSession(SessionConfig(samplerConfig = samplerFor(temperature)))

    private fun checkCancelled() {
        if (runCancelled) throw CancellationException("cancelled")
    }

    private fun setWorking(s: Session?) {
        synchronized(lock) { working = s }
    }

    // The tokens the engine reports for its last prefill, read by name because the benchmark API is experimental and
    // differs between versions; null when it is not there or not enabled.
    private fun lastPrefillTokens(s: Session): Int? = try {
        val info = s.javaClass.getMethod("getBenchmarkInfo").invoke(s)
        (info?.javaClass?.getMethod("getLastPrefillTokenCount")?.invoke(info) as? Number)?.toInt()
    } catch (_: Throwable) {
        null
    }

    private fun isContextLimit(t: Throwable): Boolean = isContextLimitMessage(t.message)

    // ---- generate (worker) ----

    private fun runGenerate(id: Int, prompt: String, split: Int, maxTokens: Int?, temperature: Double?, checkpoint: Boolean) {
        val go = synchronized(lock) {
            if (!queuedGenerates.remove(id)) {
                false
            } else {
                runningId = id
                runCancelled = false
                true
            }
        }
        if (!go) return
        try {
            generate(id, prompt, split, maxTokens, temperature, checkpoint)
        } finally {
            synchronized(lock) {
                runningId = -1
                working = null
            }
        }
    }

    private fun generate(id: Int, prompt: String, splitIn: Int, maxTokens: Int?, temperature: Double?, checkpoint: Boolean) {
        val e = engine
        if (e == null) {
            emit(mapOf("id" to id, "error" to "No LiteRT model is loaded"))
            return
        }
        val t0 = SystemClock.elapsedRealtime()
        var session: Session? = null
        var reused = 0
        var checkpointKind = "none"
        var prefillMs = 0L
        var firstTokenMs = -1L
        var chunks = 0
        var evaluated: Int? = null
        try {
            val samplerKey = temperature?.toString() ?: "default"
            // The stream call prefills its own input and cannot decode from none ("Input is empty"), so the prompt is cut at `split`,
            // a token boundary where its last control token starts (the tail is normally "<|turn>model\n"). The head is prefilled
            // and checkpointed; the tail is the stream's input. With no split the whole prompt is streamed on a fresh session.
            var cut = if (splitIn in 1 until prompt.length) splitIn else 0
            if (cut > 0 && Character.isLowSurrogate(prompt[cut]) && Character.isHighSurrogate(prompt[cut - 1])) cut -= 1
            val head = prompt.substring(0, cut)
            val tail = prompt.substring(cut)
            val tPrefill = SystemClock.elapsedRealtime()
            checkCancelled()
            if (cut == 0) {
                session = newSession(e, temperature)
                setWorking(session)
            } else {
                val best = checkpoints.best(samplerKey, head)
                reused = best?.text?.length ?: 0
                checkpointKind = if (best == null) "none" else if (best.warm) "warm" else "chat"
                session = best?.handle?.clone() ?: newSession(e, temperature)
                setWorking(session)
                checkCancelled()
                if (head.length > reused) {
                    session.runPrefill(listOf(InputData.Text(head.substring(reused))))
                    checkCancelled()
                    evaluated = lastPrefillTokens(session)
                    // Taken before decoding, so the checkpoint holds exactly the head. A side question takes none.
                    if (checkpoint) checkpoints.put(head, samplerKey, session.clone(), null)
                }
            }
            prefillMs = SystemClock.elapsedRealtime() - tPrefill

            var failure: Throwable? = null
            var capHit = false
            val finished = CountDownLatch(1)
            val s = session
            s.generateContentStream(listOf(InputData.Text(tail)), object : ResponseCallback {
                override fun onNext(response: String) {
                    if (firstTokenMs < 0) firstTokenMs = SystemClock.elapsedRealtime() - t0
                    chunks++
                    emit(mapOf("id" to id, "chunk" to response))
                    if (maxTokens != null && maxTokens > 0 && chunks >= maxTokens && !capHit) {
                        capHit = true
                        cancelProcess(s)
                    }
                }

                override fun onDone() {
                    finished.countDown()
                }

                override fun onError(throwable: Throwable) {
                    // A cancel (cancel, stop, or the token cap) is a normal end.
                    if (throwable !is CancellationException) failure = throwable
                    finished.countDown()
                }
            })
            finished.await()
            val tailTokens = lastPrefillTokens(s)
            if (tailTokens != null) evaluated = (evaluated ?: 0) + tailTokens
            val cancelled = runCancelled
            val f = failure
            if (f != null && !cancelled && !(chunks > 0 && isContextLimit(f))) throw f
            val totalMs = SystemClock.elapsedRealtime() - t0
            logRequest(prompt.length, reused, evaluated, prefillMs, firstTokenMs, chunks, totalMs, if (cancelled) "cancelled" else if (f != null) "context" else "ok")
            emitDone(id, prefillMs, firstTokenMs, totalMs, reused, checkpointKind, chunks, cancelled, f != null && !cancelled)
        } catch (t: CancellationException) {
            val totalMs = SystemClock.elapsedRealtime() - t0
            logRequest(prompt.length, reused, evaluated, prefillMs, firstTokenMs, chunks, totalMs, "cancelled")
            emitDone(id, prefillMs, firstTokenMs, totalMs, reused, checkpointKind, chunks, cancelled = true, contextCut = false)
        } catch (t: Throwable) {
            if (runCancelled) {
                // A cancel that surfaced as another exception (for example from inside a prefill).
                val totalMs = SystemClock.elapsedRealtime() - t0
                logRequest(prompt.length, reused, evaluated, prefillMs, firstTokenMs, chunks, totalMs, "cancelled")
                emitDone(id, prefillMs, firstTokenMs, totalMs, reused, checkpointKind, chunks, cancelled = true, contextCut = false)
            } else {
                warn("generate failed: $t", t)
                val m = mutableMapOf<String, Any?>("id" to id, "error" to (t.message ?: t.toString()))
                if (isContextLimit(t)) m["code"] = "context_full"
                emit(m)
            }
        } finally {
            setWorking(null)
            session?.let { closeQuietly(it) }
        }
    }

    private fun logRequest(promptChars: Int, reusedChars: Int, evaluatedTokens: Int?, prefillMs: Long, firstTokenMs: Long, generated: Int, totalMs: Long, end: String) {
        // Tokens are counted by the engine only where its benchmark info is there; Dart counts the prompt itself (vocab file).
        note(
            "request backend=$backendName promptChars=$promptChars reusedChars=$reusedChars evaluatedChars=${promptChars - reusedChars} " +
                "evaluatedTokens=${evaluatedTokens ?: "n/a"} prefillMs=$prefillMs firstTokenMs=$firstTokenMs generated=$generated totalMs=$totalMs end=$end",
        )
    }

    // ---- generate with tokens suppressed (worker) ----

    // The final try: the text Dart rendered goes whole, as one user message, through a Conversation whose template adds nothing, so
    // the engine can suppress the given token ids (the Session API cannot). The engine puts its start token in front, as for a
    // Session. No checkpoint is used. Channels are off, so the stream is the model's text as written.
    private fun runBanned(id: Int, prompt: String, banIds: List<Int>, maxTokens: Int?, temperature: Double?) {
        val go = synchronized(lock) {
            if (!queuedGenerates.remove(id)) {
                false
            } else {
                runningId = id
                runCancelled = false
                true
            }
        }
        if (!go) return
        try {
            banned(id, prompt, banIds, maxTokens, temperature)
        } finally {
            synchronized(lock) {
                runningId = -1
                workingConversation = null
            }
        }
    }

    private fun banned(id: Int, prompt: String, banIds: List<Int>, maxTokens: Int?, temperature: Double?) {
        val e = engine
        if (e == null) {
            emit(mapOf("id" to id, "error" to "No LiteRT model is loaded"))
            return
        }
        val t0 = SystemClock.elapsedRealtime()
        var conversation: Conversation? = null
        var firstTokenMs = -1L
        var chunks = 0
        fun done(end: String, cancelled: Boolean, contextCut: Boolean) {
            val totalMs = SystemClock.elapsedRealtime() - t0
            logRequest(prompt.length, 0, null, 0, firstTokenMs, chunks, totalMs, "$end bannedTokens=${banIds.size}")
            emitDone(id, 0, firstTokenMs, totalMs, 0, "none", chunks, cancelled, contextCut)
        }
        try {
            checkCancelled()
            val c = e.createConversation(
                ConversationConfig(
                    samplerConfig = samplerFor(temperature),
                    automaticToolCalling = false,
                    channels = emptyList(),
                    chatTemplate = PASS_THROUGH_TEMPLATE,
                ),
            )
            conversation = c
            synchronized(lock) { workingConversation = c }
            checkCancelled()
            var failure: Throwable? = null
            val finished = CountDownLatch(1)
            c.sendMessageAsync(
                Message.user(prompt),
                object : MessageCallback {
                    override fun onMessage(message: Message) {
                        val text = message.contents.contents.filterIsInstance<Content.Text>().joinToString("") { it.text }
                        if (text.isEmpty()) return
                        if (firstTokenMs < 0) firstTokenMs = SystemClock.elapsedRealtime() - t0
                        chunks++
                        emit(mapOf("id" to id, "chunk" to text))
                    }

                    override fun onDone() {
                        finished.countDown()
                    }

                    override fun onError(throwable: Throwable) {
                        if (throwable !is CancellationException) failure = throwable
                        finished.countDown()
                    }
                },
                suppressTokensConfig = SuppressTokensConfig(banIds),
                maxOutputToken = maxTokens?.takeIf { it > 0 },
            )
            finished.await()
            val cancelled = runCancelled
            val f = failure
            if (f != null && !cancelled && !(chunks > 0 && isContextLimit(f))) throw f
            val contextCut = f != null && !cancelled
            done(if (cancelled) "cancelled" else if (contextCut) "context" else "ok", cancelled, contextCut)
        } catch (t: Throwable) {
            if (t is CancellationException || runCancelled) {
                done("cancelled", cancelled = true, contextCut = false)
            } else {
                warn("generate with suppressed tokens failed: $t", t)
                val m = mutableMapOf<String, Any?>("id" to id, "error" to (t.message ?: t.toString()))
                if (isContextLimit(t)) m["code"] = "context_full"
                emit(m)
            }
        } finally {
            synchronized(lock) { workingConversation = null }
            try {
                conversation?.close()
            } catch (t: Throwable) {
                warn("conversation close failed: $t")
            }
        }
    }

    // ---- warm (worker) ----

    private fun runWarm(id: Int, prefix: String, temperature: Double?, checkOnly: Boolean, fresh: Boolean, chat: Boolean) {
        val result: MethodChannel.Result? = synchronized(lock) {
            val r = queuedWarms.remove(id)
            if (r != null) {
                runningId = id
                runCancelled = false
            }
            r
        }
        if (result == null) return
        try {
            reply(result, warm(prefix, temperature, checkOnly, fresh, chat))
        } catch (t: Throwable) {
            if (runCancelled) {
                reply(result, mapOf("outcome" to "stopped"))
            } else {
                warn("warm failed: $t", t)
                main.post { result.error("warm_failed", t.message ?: t.toString(), null) }
            }
        } finally {
            synchronized(lock) {
                runningId = -1
                working = null
            }
        }
    }

    private fun warm(prefix: String, temperature: Double?, checkOnly: Boolean, fresh: Boolean, chat: Boolean): Map<String, Any?> {
        val t0 = SystemClock.elapsedRealtime()
        val e = engine ?: throw IllegalStateException("No LiteRT model is loaded")
        val samplerKey = temperature?.toString() ?: "default"
        val held = checkpoints.covers(samplerKey, prefix, exact = fresh)
        if (checkOnly) {
            val outcome = if (held != null) "covered" else "read"
            note("warm check backend=$backendName chars=${prefix.length} outcome=$outcome")
            val m = mutableMapOf<String, Any?>("outcome" to outcome)
            held?.tokens?.let { m["tokens"] = it }
            return m
        }
        if (held != null || prefix.isEmpty()) {
            val m = mutableMapOf<String, Any?>("outcome" to "read")
            held?.tokens?.let { m["tokens"] = it }
            return m
        }
        var session: Session? = null
        var kept = false
        try {
            checkCancelled()
            // Start from the longest checkpoint that already starts the prefix (a warm after a changed prompt reuses what it can).
            val base = checkpoints.best(samplerKey, prefix)
            val reused = base?.text?.length ?: 0
            session = base?.handle?.clone() ?: newSession(e, temperature)
            setWorking(session)
            checkCancelled()
            session.runPrefill(listOf(InputData.Text(prefix.substring(reused))))
            checkCancelled()
            val tokens = lastPrefillTokens(session)?.let { it + (base?.tokens ?: 0) }
            checkpoints.put(prefix, samplerKey, session, tokens, warm = !chat)
            kept = true
            val ms = SystemClock.elapsedRealtime() - t0
            note("warm backend=$backendName chat=$chat chars=${prefix.length} reusedChars=$reused evaluatedTokens=${tokens ?: "n/a"} ms=$ms")
            val m = mutableMapOf<String, Any?>("outcome" to "read")
            tokens?.let { m["tokens"] = it }
            return m
        } finally {
            setWorking(null)
            if (!kept) session?.let { closeQuietly(it) }
        }
    }
}
