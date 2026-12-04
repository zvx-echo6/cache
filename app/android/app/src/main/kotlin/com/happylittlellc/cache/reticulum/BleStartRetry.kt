package com.happylittlellc.cache.reticulum

/** Owns one asynchronous platform start. Old callbacks cannot fail a replacement start. */
internal class BleStartRetry(private val minimumStartIntervalMillis: Long) {
    class Attempt internal constructor()

    private var current: Attempt? = null
    private var started = false
    private var terminalFailure = false
    private var failures = 0
    private var retryAtMillis = 0L
    private var lastStartMillis: Long? = null

    @Synchronized fun begin(nowMillis: Long): Attempt? {
        if (current != null || terminalFailure || nowMillis < retryAtMillis ||
            lastStartMillis?.let { nowMillis - it < minimumStartIntervalMillis } == true
        ) return null
        return Attempt().also {
            current = it
            started = false
            lastStartMillis = nowMillis
        }
    }

    @Synchronized fun owns(attempt: Attempt): Boolean = current === attempt

    @Synchronized fun started(attempt: Attempt): Boolean {
        if (current !== attempt) return false
        started = true
        return true
    }

    @Synchronized fun failed(
        attempt: Attempt,
        nowMillis: Long,
        retryable: Boolean,
        minimumDelayMillis: Long = 0,
    ): Boolean {
        if (current !== attempt) return false
        if (started && lastStartMillis?.let { nowMillis - it >= 60_000L } == true) failures = 0
        current = null
        started = false
        terminalFailure = !retryable
        failures = (failures + 1).coerceAtMost(3)
        // Two short recovery attempts, then at most one attempt per minute while still wanted.
        // Only sustained operation resets the failure count; immediate start success is insufficient.
        val delay = when (failures) { 1 -> 5_000L; 2 -> 15_000L; else -> 60_000L }
        retryAtMillis = nowMillis + maxOf(delay, minimumDelayMillis)
        return true
    }

    @Synchronized fun isStarted(): Boolean = current != null && started

    @Synchronized fun stop() {
        current = null
        started = false
        terminalFailure = false
        failures = 0
        retryAtMillis = 0
        // Keep the rate limit across policy off/on within this adapter session.
    }
}
