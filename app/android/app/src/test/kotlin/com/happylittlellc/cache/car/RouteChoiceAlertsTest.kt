package com.happylittlellc.cache.car

import android.os.Looper
import androidx.car.app.HostException
import androidx.car.app.OnDoneCallback
import androidx.car.app.model.Alert
import androidx.car.app.model.AlertCallback
import java.time.Duration
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class RouteChoiceAlertsTest {
    private val shown = mutableListOf<Alert>()
    private val dismissed = mutableListOf<Int>()
    private val accepted = mutableListOf<CarRouteChoice>()
    private val alerts = RouteChoiceAlerts({ shown += it }, { dismissed += it }, { accepted += it })
    private val hostReply = object : OnDoneCallback {}

    private fun choice(token: String = "first", revision: Long = 7, remainingMs: Long = 15_000) = CarRouteChoice(
        token, revision, "Bypass Road", "closure", 240, "closure", System.currentTimeMillis() + remainingMs,
        "Take Bypass Road", "Avoids the reported closure · 4 min longer", "Take Bypass Road",
    )

    private fun take(alert: Alert) {
        alert.actions.single().onClickDelegate!!.sendClick(hostReply)
        shadowOf(Looper.getMainLooper()).idle()
    }

    @Test
    fun oneActionAcceptsTheRenderedTokenAndRevisionOnlyOnce() {
        val first = choice()
        alerts.update(first)
        alerts.update(first.copy())
        val alert = shown.single()
        assertEquals(first.token.hashCode(), alert.id)
        assertEquals(first.alertTitle, alert.title.toString())
        assertEquals(first.alertSubtitle, alert.subtitle.toString())
        assertEquals(10_000L, alert.durationMillis)
        assertEquals("Take", alert.actions.single().title.toString())
        take(alert)
        take(alert)
        alerts.update(first)
        assertEquals(listOf(first), accepted)
        assertEquals(listOf(alert.id), dismissed)
        assertEquals(1, shown.size)
    }

    @Test
    fun replacementInvalidatesBothTheOldPressAndTheOldDismissal() {
        alerts.update(choice())
        val first = shown.single()
        val next = choice("second", 8)
        alerts.update(next)
        assertEquals(listOf(first.id), dismissed)
        first.callbackDelegate!!.sendDismiss(hostReply)
        take(first)
        assertTrue(accepted.isEmpty())
        take(shown.last())
        assertEquals(listOf(next), accepted)
    }

    @Test
    fun theEarlierPhoneDeadlineDismissesWithoutAnotherTrip() {
        val offer = choice(remainingMs = 2_000)
        alerts.update(offer)
        val alert = shown.single()
        assertEquals(2_000L, alert.durationMillis)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(2_000))
        assertEquals(listOf(alert.id), dismissed)
        take(alert)
        alerts.update(offer)
        alerts.update(choice("expired", remainingMs = 0))
        assertTrue(accepted.isEmpty())
        assertEquals(1, shown.size)
    }

    @Test
    fun hostTimeoutOrRefusalDoesNotAcceptOrRetryTheOffer() {
        val first = choice()
        alerts.update(first)
        val alert = shown.single()
        alert.callbackDelegate!!.sendCancel(AlertCallback.REASON_TIMEOUT, hostReply)
        alert.callbackDelegate!!.sendDismiss(hostReply)
        take(alert)
        alerts.update(first)
        assertTrue(accepted.isEmpty())
        assertTrue(dismissed.isEmpty())
        assertEquals(1, shown.size)

        var attempts = 0
        val rejectingHost = RouteChoiceAlerts(
            show = {
                attempts++
                throw HostException("Host refused the alert")
            },
            dismiss = {},
            accept = { accepted += it },
        )
        rejectingHost.update(first)
        rejectingHost.update(first)
        rejectingHost.clear()
        assertEquals(1, attempts)
        assertTrue(accepted.isEmpty())
    }
}
