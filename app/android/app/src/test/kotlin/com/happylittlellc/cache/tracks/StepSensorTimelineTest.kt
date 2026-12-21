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
}
