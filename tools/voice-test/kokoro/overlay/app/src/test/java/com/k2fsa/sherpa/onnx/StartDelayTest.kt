package com.k2fsa.sherpa.onnx

import org.junit.Assert.assertEquals
import org.junit.Test

class StartDelayTest {
    @Test
    fun splitsAtSentenceEndsAndCommas() {
        assertEquals(
            listOf("In four hundred feet,", "turn left onto Main Street."),
            PieceSplitter.split("In four hundred feet, turn left onto Main Street."),
        )
        assertEquals(
            listOf("At the roundabout,", "take the second exit onto Broadway Avenue,", "then keep right."),
            PieceSplitter.split("At the roundabout, take the second exit onto Broadway Avenue, then keep right."),
        )
        assertEquals(
            listOf("one two three;", "four five six.", "seven eight nine."),
            PieceSplitter.split("one two three; four five six. seven eight nine."),
        )
    }

    @Test
    fun shortPromptStaysOnePiece() {
        assertEquals(listOf("Turn right."), PieceSplitter.split("Turn right."))
        assertEquals(listOf("Hello."), PieceSplitter.split("Hello."))
    }

    @Test
    fun shortPiecesMergeForwardAndAShortLastPieceJoinsThePrevious() {
        assertEquals(listOf("Go on. Turn right now,", "then stop please."), PieceSplitter.split("Go on. Turn right now, then stop please."))
        assertEquals(listOf("Go on. Turn right now, please."), PieceSplitter.split("Go on. Turn right now, please."))
        assertEquals(
            listOf("You have arrived at your destination,", "on the left."),
            PieceSplitter.split("You have arrived at your destination, on the left."),
        )
    }

    @Test
    fun punctuationInsideAWordIsNotABreak() {
        assertEquals(listOf("go 1.5 miles, now please."), PieceSplitter.split("go 1.5 miles, now please."))
    }

    @Test
    fun emptyTextHasNoPieces() {
        assertEquals(emptyList<String>(), PieceSplitter.split("  "))
    }

    @Test
    fun ledgerCountsEveryRunDryWait() {
        val ledger = PlaybackLedger(1000)
        listOf(200 to 100, 240 to 30, 325 to 50, 460 to 80, 550 to 50).forEach { ledger.add(ns(it.first), it.second) }
        assertEquals(ns(200), ledger.firstNs)
        assertEquals(listOf(ns(80), ns(10)), ledger.gapsNs)
        assertEquals(2, ledger.gapCount)
        assertEquals(ns(90), ledger.gapTotalNs)
        assertEquals(ns(80), ledger.maxGapNs)
    }

    @Test
    fun ledgerWithOneEnqueueOrBackToBackPiecesHasNoGap() {
        val one = PlaybackLedger(1000)
        one.add(ns(500), 1000)
        assertEquals(0, one.gapCount)
        val back = PlaybackLedger(1000)
        back.add(ns(0), 100)
        back.add(ns(100), 100)
        back.add(ns(150), 100)
        assertEquals(0, back.gapCount)
        assertEquals(0L, back.gapTotalNs)
        assertEquals(0L, back.maxGapNs)
    }

    @Test
    fun silenceAtTheEdgesIsMeasuredBelowMinus50Dbfs() {
        val samples = FloatArray(350)
        for (i in 100 until 300) samples[i] = 0.5f
        samples[10] = 0.001f // about -60 dBFS, still silence
        val edges = SilenceMeasure.edges(samples, 1000)
        assertEquals(100.0, edges.leadMs, 1e-9)
        assertEquals(50.0, edges.trailMs, 1e-9)
    }

    @Test
    fun silenceHandlesAllSilentAndEmptyClips() {
        assertEquals(EdgeSilence(100.0, 0.0), SilenceMeasure.edges(FloatArray(100), 1000))
        assertEquals(EdgeSilence(0.0, 0.0), SilenceMeasure.edges(FloatArray(0), 1000))
        val loud = floatArrayOf(0.4f, 0.4f)
        assertEquals(EdgeSilence(0.0, 0.0), SilenceMeasure.edges(loud, 1000))
    }

    private fun ns(ms: Int) = ms * 1_000_000L
}
