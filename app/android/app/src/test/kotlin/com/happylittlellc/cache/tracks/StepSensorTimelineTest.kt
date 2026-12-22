package com.happylittlellc.cache.tracks

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class StepSensorTimelineTest {
    @Test
    fun cachedFirstCountIsTheBaselineAtRegistration() {
        val timeline = StepSensorTimeline(1000)
        assertEquals(1000L, timeline.record(100, 1005))
        assertEquals(1100L, timeline.record(1100, 1150))
        assertNull(timeline.record(1100, 1170))
        assertNull(timeline.record(1050, 1180))
        assertEquals(1200L, timeline.record(1200, 1220))
    }

    @Test
    fun differentSensorClockUsesDeliveryTimeAfterTheBaseline() {
        val timeline = StepSensorTimeline(1000)
        assertEquals(1000L, timeline.record(100, 1005))
        assertEquals(1100L, timeline.record(200, 1100))
        assertNull(timeline.record(200, 1150))
        assertEquals(1200L, timeline.record(300, 1200))
    }

    @Test
    fun flushKeepsTheLatestReadingAtTheStopBoundary() {
        val capture = StepFlushCapture(cutoff = 10000L)
        assertEquals(true, capture.accept(mapOf("count" to 511L, "time_ms" to 9998L)))
        assertEquals(true, capture.accept(mapOf("count" to 512L, "time_ms" to 10000L)))
        assertEquals(false, capture.accept(mapOf("count" to 513L, "time_ms" to 10001L)))
        assertEquals(512L, capture.latest?.get("count"))
    }

    @Test
    fun lateEventChannelReceivesTheBaselineAndLatestCumulativeCountOnce() {
        val readings = StepCounterReadings(epoch = 7, registeredAt = 1_000_000_000L)
        val delivered = mutableListOf<Map<String, Long>>()
        readings.add(Float.NaN, 100L, 1_005_000_000L, 10_005L, null)
        readings.add(500f, 200L, 1_006_000_000L, 10_006L, null)
        readings.add(505f, 2_000_000_000L, 2_003_000_000L, 11_003L, null)
        readings.add(550f, 31_000_000_000L, 31_004_000_000L, 40_004L, null)

        readings.flush(delivered::add)
        readings.flush(delivered::add)
        readings.add(554f, 33_000_000_000L, 33_002_000_000L, 42_002L, delivered::add)

        assertEquals(listOf(500L, 550L, 554L), delivered.map { it["count"] })
        assertEquals(listOf(7L, 7L, 7L), delivered.map { it["epoch"] })
        assertEquals(listOf(1000L, 31000L, 33000L), delivered.map { it["boot_ms"] })
        assertEquals(listOf(10000L, 40000L, 42000L), delivered.map { it["time_ms"] })
    }
}
