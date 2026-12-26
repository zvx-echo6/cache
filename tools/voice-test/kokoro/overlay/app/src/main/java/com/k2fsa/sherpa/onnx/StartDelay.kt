package com.k2fsa.sherpa.onnx

import kotlin.math.abs
import kotlin.math.pow

/**
 * Splits a prompt into pieces for synthesis: at sentence ends first, then at commas and semicolons.
 * Pieces under [MIN_WORDS] words are merged into the next piece (a short last piece joins the previous one).
 * This is a machine format step for synthesis, not language understanding.
 */
internal object PieceSplitter {
    const val MIN_WORDS = 3
    private const val BREAKS = ".!?,;"

    fun wordCount(text: String): Int =
        text.split(Regex("\\s+")).count { word -> word.any { it.isLetterOrDigit() } }

    fun split(text: String): List<String> {
        val raw = mutableListOf<String>()
        val current = StringBuilder()
        text.forEachIndexed { index, ch ->
            current.append(ch)
            val atBreak = ch in BREAKS && (index + 1 == text.length || text[index + 1].isWhitespace())
            if (atBreak) {
                val piece = current.toString().trim()
                if (piece.isNotEmpty()) raw.add(piece)
                current.setLength(0)
            }
        }
        val rest = current.toString().trim()
        if (rest.isNotEmpty()) raw.add(rest)

        val merged = mutableListOf<String>()
        var pending = ""
        for (piece in raw) {
            pending = if (pending.isEmpty()) piece else "$pending $piece"
            if (wordCount(pending) >= MIN_WORDS) {
                merged.add(pending)
                pending = ""
            }
        }
        if (pending.isNotEmpty()) {
            if (merged.isEmpty()) merged.add(pending) else merged[merged.size - 1] = merged.last() + " " + pending
        }
        return merged
    }
}

/**
 * Virtual playback accounting. Playback starts at the first enqueued audio. Each later enqueue that
 * arrives after the buffered audio has run out is one gap, as long as the wait.
 */
internal class PlaybackLedger(private val rate: Int) {
    private var started = false
    private var first = 0L
    private var bufferedUntil = 0L
    private val gaps = mutableListOf<Long>()

    val firstNs: Long get() = first
    val gapsNs: List<Long> get() = gaps
    val gapCount: Int get() = gaps.size
    val gapTotalNs: Long get() = gaps.sum()
    val maxGapNs: Long get() = gaps.maxOrNull() ?: 0L

    fun add(atNs: Long, frames: Int) {
        if (!started) {
            started = true
            first = atNs
            bufferedUntil = atNs
        } else if (atNs > bufferedUntil) {
            gaps.add(atNs - bufferedUntil)
        }
        bufferedUntil = maxOf(bufferedUntil, atNs) + frames.toLong() * 1_000_000_000L / rate
    }
}

internal data class EdgeSilence(val leadMs: Double, val trailMs: Double)

/** Leading and trailing time below a level, default minus 50 dBFS. Samples are floats in -1..1. */
internal object SilenceMeasure {
    const val THRESHOLD_DBFS = -50.0

    fun edges(samples: FloatArray, rate: Int, thresholdDbfs: Double = THRESHOLD_DBFS): EdgeSilence {
        if (samples.isEmpty()) return EdgeSilence(0.0, 0.0)
        val limit = 10.0.pow(thresholdDbfs / 20.0)
        var first = -1
        for (i in samples.indices) {
            if (abs(samples[i].toDouble()) >= limit) {
                first = i
                break
            }
        }
        if (first < 0) return EdgeSilence(samples.size * 1000.0 / rate, 0.0)
        var last = first
        for (i in samples.indices.reversed()) {
            if (abs(samples[i].toDouble()) >= limit) {
                last = i
                break
            }
        }
        return EdgeSilence(first * 1000.0 / rate, (samples.size - 1 - last) * 1000.0 / rate)
    }
}
