package com.happylittlellc.cache.reticulum

import org.junit.Assert.*
import org.junit.Test

class BleStartRetryTest {
    @Test fun asynchronousFailureMakesRoomForARateLimitedReplacement() {
        val state = BleStartRetry(10_000)
        val first = state.begin(0)!!
        assertTrue(state.started(first))
        assertTrue(state.isStarted())
        assertTrue(state.failed(first, 1, true))
        assertFalse(state.isStarted())
        assertNull(state.begin(9_999))
        val replacement = state.begin(10_000)!!
        assertTrue(state.started(replacement))
        assertFalse(state.failed(first, 10_001, true))
        assertTrue("late old failure must preserve the replacement", state.isStarted())
    }

    @Test fun repeatedTransientFailuresBackOffInsteadOfSpinning() {
        val state = BleStartRetry(10_000)
        assertTrue(state.failed(state.begin(0)!!, 0, true))
        assertTrue(state.failed(state.begin(10_000)!!, 10_000, true))
        assertNull(state.begin(24_999))
        assertTrue(state.failed(state.begin(25_000)!!, 25_000, true))
        assertNull(state.begin(84_999))
        assertTrue(state.failed(state.begin(85_000)!!, 85_000, true))
        assertNull(state.begin(144_999))
        assertNotNull(state.begin(145_000))
    }

    @Test fun platformThrottlingWaitsAMinute() {
        val state = BleStartRetry(10_000)
        assertTrue(state.failed(state.begin(0)!!, 0, true, 60_000))
        assertNull(state.begin(59_999))
        assertNotNull(state.begin(60_000))
    }

    @Test fun sustainedOperationRestoresTheShortRecoveryBudget() {
        val state = BleStartRetry(10_000)
        state.failed(state.begin(0)!!, 0, true)
        state.failed(state.begin(10_000)!!, 10_000, true)
        state.failed(state.begin(25_000)!!, 25_000, true)
        val healthy = state.begin(85_000)!!
        state.started(healthy)
        state.failed(healthy, 145_000, true)
        assertNull(state.begin(149_999))
        assertNotNull(state.begin(150_000))
    }

    @Test fun unsupportedFailureIsTerminalUntilPolicyRestartsTheComponent() {
        val state = BleStartRetry(10_000)
        val old = state.begin(0)!!
        assertTrue(state.failed(old, 0, false))
        assertNull(state.begin(600_000))
        state.stop()
        val replacement = state.begin(600_000)!!
        assertFalse(state.started(old))
        assertTrue(state.started(replacement))
    }

    @Test fun policyOffOnInvalidatesCallbacksWithoutBypassingTheStartRateLimit() {
        val state = BleStartRetry(10_000)
        val old = state.begin(0)!!
        state.stop()
        assertNull(state.begin(1))
        assertFalse(state.started(old))
        assertFalse(state.failed(old, 1, false))
        assertNotNull(state.begin(10_000))
    }
}
