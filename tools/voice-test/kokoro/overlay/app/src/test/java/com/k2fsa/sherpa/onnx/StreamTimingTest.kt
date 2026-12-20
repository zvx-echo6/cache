package com.k2fsa.sherpa.onnx

import org.junit.Assert.assertEquals
import org.junit.Test

class StreamTimingTest {
    @Test
    fun singleCallbackCanCarryTheWholeUtterance() {
        val result = PcmDelivery.measure(listOf(chunk(200, 1000)), ns(210), 1000, 1000)
        assertEquals("whole_callback", result.kind)
        assertEquals(ns(200), result.firstNs)
        assertEquals(1, result.callbackCount)
        assertEquals(emptyList<Long>(), result.gapsNs)
    }

    @Test
    fun gapsUseTheEntireBufferedAudioAndResumeAfterAnUnderrun() {
        val result = PcmDelivery.measure(
            listOf(chunk(200, 100), chunk(240, 30), chunk(325, 50), chunk(460, 80), chunk(550, 50)),
            ns(560), 310, 1000,
        )
        assertEquals("multiple_callbacks", result.kind)
        assertEquals(listOf(ns(80), ns(10)), result.gapsNs)
    }

    @Test
    fun returnedTailIsUnavailableUntilTheCallReturns() {
        val result = PcmDelivery.measure(listOf(chunk(200, 100)), ns(330), 120, 1000)
        assertEquals("callbacks_plus_return", result.kind)
        assertEquals(listOf(ns(30)), result.gapsNs)
    }

    @Test
    fun returnedOnlyAudioHasNoPlaybackUnderrun() {
        val result = PcmDelivery.measure(emptyList(), ns(200), 1000, 1000)
        assertEquals("return_only", result.kind)
        assertEquals("return", result.firstSource)
        assertEquals(0, result.callbackCount)
        assertEquals(emptyList<Long>(), result.gapsNs)
    }

    private fun chunk(ms: Int, frames: Int) = PcmChunk(ns(ms), frames)
    private fun ns(ms: Int) = ms * 1_000_000L
}
