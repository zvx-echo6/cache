@file:OptIn(com.google.ai.edge.litertlm.ExperimentalApi::class)

import com.google.ai.edge.litertlm.InputData
import com.google.ai.edge.litertlm.ResponseCallback
import com.google.ai.edge.litertlm.Session
import com.google.ai.edge.litertlm.SessionConfig
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CancellationException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

// Cases for the LFM2.5 .litertlm files, the header check and the speed side info (S0, LiteRT-LM 0.21.0, Sherman JVM CPU).

// ---- header check: does the file carry prompt_templates and/or a Jinja chat template? Same walk as app litertlm_header.dart. ----

internal fun headerCheck(path: String) {
    println("== header check: $path")
    RandomAccessFile(path, "r").use { f ->
        fun read(a: Long, b: Long): ByteArray {
            val arr = ByteArray((b - a).toInt())
            f.seek(a)
            f.readFully(arr)
            return arr
        }
        val head = read(0, 32)
        if (String(head, 0, 8, Charsets.US_ASCII) != "LITERTLM") {
            println("header: not a LITERTLM file")
            return
        }
        val hb = ByteBuffer.wrap(head).order(ByteOrder.LITTLE_ENDIAN)
        println("header: version u32s ${hb.getInt(8)} ${hb.getInt(12)} ${hb.getInt(16)}")
        val headerEnd = hb.getLong(24)
        val buf = read(32, headerEnd)
        val bb = ByteBuffer.wrap(buf).order(ByteOrder.LITTLE_ENDIAN)
        fun u32(o: Int): Int = bb.getInt(o)

        fun table(o: Int): Pair<Int, List<Int>> {
            val vt = o - bb.getInt(o)
            val vlen = bb.getShort(vt).toInt() and 0xffff
            val n = (vlen - 4) / 2
            return o to List(n) { i -> bb.getShort(vt + 4 + 2 * i).toInt() and 0xffff }
        }

        fun field(t: Pair<Int, List<Int>>, i: Int): Int? = if (i < t.second.size && t.second[i] != 0) t.first + t.second[i] else null
        fun deref(p: Int): Int = p + u32(p)

        val root = table(u32(0))
        val sectionsAt = field(root, 1) ?: run { println("header: no section list"); return }
        val sm = table(deref(sectionsAt))
        val listAt = field(sm, 0) ?: run { println("header: no sections"); return }
        val vec = deref(listAt)
        val count = u32(vec)
        var metaBegin = -1L
        var metaEnd = -1L
        val types = ArrayList<String>()
        for (i in 0 until count) {
            val t = table(deref(vec + 4 + 4 * i))
            val b = field(t, 1)
            val en = field(t, 2)
            val ty = field(t, 3)
            if (b == null || en == null || ty == null) continue
            val type = buf[ty].toInt()
            val begin = bb.getLong(b)
            val end = bb.getLong(en)
            types.add("type $type [$begin..$end)")
            if (type == 5 && metaBegin < 0) {
                metaBegin = begin
                metaEnd = end
            }
        }
        println("header: ${types.size} sections: ${types.joinToString("; ")}")
        if (metaBegin < 0) {
            println("header RESULT: no LlmMetadata section; prompt_templates=false jinja=false")
            return
        }
        val b = read(metaBegin, metaEnd)
        var i = 0
        fun varint(): Long {
            var r = 0L
            var s = 0
            while (true) {
                val c = b[i++].toInt() and 0xff
                r = r or ((c and 0x7f).toLong() shl s)
                s += 7
                if (c < 0x80) return r
            }
        }
        var jinja: String? = null
        var templates = false
        val fields = ArrayList<String>()
        while (i < b.size) {
            val key = varint().toInt()
            val fld = key shr 3
            when (key and 7) {
                0 -> fields.add("$fld=varint(${varint()})")
                1 -> { i += 8; fields.add("$fld=fixed64") }
                2 -> {
                    val n = varint().toInt()
                    val s = String(b, i, n, Charsets.UTF_8)
                    if (fld == 7) jinja = s
                    if (fld == 3) {
                        templates = true
                        println("header: prompt_templates (field 3) bytes: ${esc(s).take(600)}")
                    }
                    fields.add("$fld=bytes($n)")
                    i += n
                }
                5 -> { i += 4; fields.add("$fld=fixed32") }
                else -> { println("header: unknown wire type"); return }
            }
        }
        println("header: LlmMetadata top-level fields: ${fields.joinToString(" ")}")
        if (jinja != null) println("header: jinja template (${jinja.length} chars) starts: ${esc(jinja.take(300))}")
        println("header RESULT: prompt_templates=$templates jinja=${jinja != null}")
    }
}

// ---- streaming with an optional cancel after N chunks ----

internal class Run(val text: String, val chunks: List<String>, val cancelled: Boolean, val error: Throwable?, val firstMs: Long, val totalMs: Long)

// Streams [input] (prefilled by the engine first) or, with a null input, what is already prefilled. After [cancelAfter] chunks it
// calls cancelProcess.
internal fun streamRun(s: Session, input: String?, cancelAfter: Int = Int.MAX_VALUE, limitS: Long = 150): Run {
    val sb = StringBuilder()
    val chunks = ArrayList<String>()
    var err: Throwable? = null
    var cancelled = false
    var asked = false
    var first = -1L
    val t0 = System.nanoTime()
    val done = CountDownLatch(1)
    val cb = object : ResponseCallback {
        override fun onNext(response: String) {
            if (first < 0) first = (System.nanoTime() - t0) / 1_000_000
            sb.append(response)
            chunks.add(response)
            if (chunks.size >= cancelAfter && !asked) {
                asked = true
                s.cancelProcess()
            }
        }

        override fun onDone() = done.countDown()

        override fun onError(throwable: Throwable) {
            if (throwable is CancellationException) cancelled = true else err = throwable
            done.countDown()
        }
    }
    if (input != null) s.generateContentStream(listOf(InputData.Text(input)), cb) else s.runDecodeStream(cb)
    if (!done.await(limitS, TimeUnit.SECONDS)) {
        s.cancelProcess()
        done.await(20, TimeUnit.SECONDS)
        if (err == null) err = IllegalStateException("stream timed out after $limitS s")
    }
    return Run(sb.toString(), chunks, cancelled || asked, err, first, (System.nanoTime() - t0) / 1_000_000)
}

private fun bench(tag: String, s: Session) {
    attempt("$tag benchmark") {
        val b = s.getBenchmarkInfo()
        println("$tag BenchmarkInfo: prefillTokens=${b.lastPrefillTokenCount} prefill=${"%.1f".format(b.lastPrefillTokensPerSecond)} tok/s decodeTokens=${b.lastDecodeTokenCount} decode=${"%.1f".format(b.lastDecodeTokensPerSecond)} tok/s ttft=${"%.2f".format(b.timeToFirstTokenInSecond)} s")
    }
}

private const val FILLER = "The quick brown fox jumps over the lazy dog near the river bank while the farmers carry water to the field. "

// Prefill and decode speed on this machine's CPU: side info, not the phone numbers.
internal fun speedCheck(tag: String, pre: String, post: String) {
    println("== speed ($tag): ~1,500-token prefill, then 64 decoded chunks")
    attempt("speed $tag") {
        val s = fresh()
        val body = pre + FILLER.repeat(100)
        val t0 = System.nanoTime()
        prefill(s, body)
        val prefillMs = (System.nanoTime() - t0) / 1_000_000
        bench("speed $tag after prefill", s)
        val r = streamRun(s, post, cancelAfter = 64)
        println("speed $tag: ${body.length} chars prefilled in $prefillMs ms; stream ${r.chunks.size} chunks, first chunk after ${r.firstMs} ms, total ${r.totalMs} ms; chunk rate after the first ${if (r.chunks.size > 1) "%.1f".format((r.chunks.size - 1) * 1000.0 / (r.totalMs - r.firstMs)) else "n/a"} chunks/s")
        bench("speed $tag after decode", s)
        s.close()
    }
}

// ---- LFM2.5 ChatML cases ----

private const val LFM_TOOLS =
    "List of tools: <|tool_list_start|>[{\"name\": \"search\", \"description\": \"Search the library.\", \"parameters\": {\"type\": \"object\", \"properties\": {\"query\": {\"type\": \"string\", \"description\": \"What to search for.\"}}, \"required\": [\"query\"]}}]<|tool_list_end|>"
private const val LFM_SYS = "<|im_start|>system\nYou are a helpful assistant. Use the search tool for any factual question.\n$LFM_TOOLS<|im_end|>\n"
private const val LFM_USER = "<|im_start|>user\nHow do I purify water when camping?<|im_end|>\n<|im_start|>assistant\n"
private const val LFM_SIMPLE = "<|im_start|>user\nWhat is 2+2? Answer in one word.<|im_end|>\n<|im_start|>assistant\n"
private const val CAP = 200

internal fun lfmCases() {
    val cfgDefault = SessionConfig(samplerConfig = greedy, maxOutputTokens = CAP)
    val cfgRaw = SessionConfig(samplerConfig = greedy, maxOutputTokens = CAP, applyPromptTemplate = false)
    sessionConfig = cfgDefault

    println("== (L0) raw ChatML prefill: default session vs applyPromptTemplate=false")
    var outDefault = ""
    attempt("(L0) default") {
        val s = fresh()
        prefill(s, LFM_SIMPLE)
        outDefault = decode(s)
        show("(L0) default config output:", outDefault)
        bench("(L0) default", s)
        s.close()
    }
    attempt("(L0) raw") {
        sessionConfig = cfgRaw
        val s = fresh()
        prefill(s, LFM_SIMPLE)
        val o = decode(s)
        show("(L0) applyPromptTemplate=false output:", o)
        println("(L0) default and applyPromptTemplate=false identical (no template wrapping when equal): ${o == outDefault}")
        s.close()
    }
    sessionConfig = cfgDefault

    println("== (L1) explicit <|startoftext|> in the prompt vs none")
    attempt("(L1)") {
        val s = fresh()
        prefill(s, "<|startoftext|>$LFM_SIMPLE")
        val o = decode(s)
        show("(L1) with explicit BOS:", o)
        println("(L1) same as without explicit BOS: ${o == outDefault}")
        s.close()
    }

    println("== (L2) tool list in the system text; tool-call markers as plain text")
    val full = LFM_SYS + LFM_USER
    var outFull = ""
    attempt("(L2)") {
        val s = fresh()
        prefill(s, full)
        val r = streamRun(s, null)
        outFull = r.text
        show("(L2) output:", r.text)
        println("(L2) chunks (${r.chunks.size}): ${r.chunks.take(40).joinToString("|") { esc(it) }}")
        println("(L2) has <|tool_call_start|> as text: ${r.text.contains("<|tool_call_start|>")}")
        println("(L2) has <|tool_call_end|> as text: ${r.text.contains("<|tool_call_end|>")}")
        println("(L2) has <|im_end|> as text: ${r.text.contains("<|im_end|>")}")
        println("(L2) has <think> as text: ${r.text.contains("<think>")}")
        println("(L2) error: ${r.error}")
        bench("(L2)", s)
        s.close()
    }

    println("== (L3) clone of a prefilled checkpoint + rest vs full prefill (greedy)")
    val cuts = listOf("system turn" to LFM_SYS.length, "inside the user turn" to LFM_SYS.length + "<|im_start|>user\n".length)
    for ((name, cut) in cuts) {
        attempt("(L3) $name") {
            val ckpt = fresh()
            prefill(ckpt, full.substring(0, cut))
            val w = ckpt.clone()
            prefill(w, full.substring(cut))
            val o = decode(w)
            show("(L3) checkpoint at $name, clone + rest:", o)
            println("(L3) identical to the full prefill ($name): ${o == outFull}")
            val w2 = ckpt.clone()
            prefill(w2, full.substring(cut))
            println("(L3) second clone of the same checkpoint ($name) identical: ${decode(w2) == outFull}")
            w.close()
            w2.close()
            ckpt.close()
        }
    }

    println("== (L4) cancelProcess mid-stream, then a fresh clone of the checkpoint")
    attempt("(L4)") {
        val ckpt = fresh()
        prefill(ckpt, LFM_SYS)
        val w = ckpt.clone()
        prefill(w, LFM_USER)
        val r = streamRun(w, null, cancelAfter = 8)
        println("(L4) cancelled stream: ${r.chunks.size} chunks, cancelled=${r.cancelled}, error=${r.error}, ended in ${r.totalMs} ms")
        show("(L4) partial text:", r.text)
        // is the cancelled session itself still usable?
        attempt("(L4) cancelled session reused") {
            val r2 = streamRun(w, null, cancelAfter = 4)
            println("(L4) cancelled session decoded again: ${r2.chunks.size} chunks, error=${r2.error}")
        }
        w.close()
        val w2 = ckpt.clone()
        prefill(w2, LFM_USER)
        val o = decode(w2)
        show("(L4) fresh clone of the checkpoint after the cancel:", o)
        println("(L4) fresh clone after cancel identical to the full prefill: ${o == outFull}")
        w2.close()
        ckpt.close()
    }

    println("== (L5) cancelProcess during runPrefill")
    attempt("(L5)") {
        val long = LFM_SYS + "<|im_start|>user\n" + FILLER.repeat(100)
        val base = fresh()
        val t0 = System.nanoTime()
        prefill(base, long)
        val baseMs = (System.nanoTime() - t0) / 1_000_000
        base.close()
        println("(L5) uninterrupted prefill of ${long.length} chars: $baseMs ms")
        val ckpt = fresh()
        prefill(ckpt, LFM_SYS)
        val w = ckpt.clone()
        val delay = maxOf(300L, baseMs / 4)
        val th = Thread {
            Thread.sleep(delay)
            println("(L5) cancelProcess() after $delay ms")
            w.cancelProcess()
        }
        val t1 = System.nanoTime()
        th.start()
        var outcome = "returned normally"
        try {
            prefill(w, long.substring(LFM_SYS.length))
        } catch (t: Throwable) {
            outcome = "threw $t"
        }
        val ms = (System.nanoTime() - t1) / 1_000_000
        th.join()
        println("(L5) interrupted prefill: $outcome after $ms ms (uninterrupted $baseMs ms); interrupted early: ${ms < baseMs * 0.8}")
        attempt("(L5) cancelled session reused") {
            val r = streamRun(w, "<|im_end|>\n<|im_start|>assistant\n", cancelAfter = 4)
            println("(L5) cancelled session streamed again: ${r.chunks.size} chunks, error=${r.error}")
        }
        w.close()
        val w2 = ckpt.clone()
        prefill(w2, LFM_USER)
        val o = decode(w2)
        println("(L5) fresh clone of the checkpoint after the cancelled prefill identical to the full prefill: ${o == outFull}")
        w2.close()
        ckpt.close()
    }

    speedCheck("lfm", "<|im_start|>user\n", "<|im_end|>\n<|im_start|>assistant\n")
}
