package com.happylittlellc.cache.car

import android.os.Handler
import android.os.Looper
import androidx.car.app.HostException
import androidx.car.app.model.Action
import androidx.car.app.model.Alert
import androidx.car.app.model.AlertCallback
import androidx.car.app.model.CarText

/** One offer per token on the guidance template. All host calls and button callbacks run on the main thread. */
internal class RouteChoiceAlerts(
    private val show: (Alert) -> Unit,
    private val dismiss: (Int) -> Unit,
    private val accept: (CarRouteChoice) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private var shown: CarRouteChoice? = null
    private var lastToken: String? = null
    private var deadline = 0L
    private val expiry = Runnable { clear() }

    fun update(choice: CarRouteChoice?) {
        if (choice?.token != shown?.token) clear()
        if (choice == null || choice.token == lastToken) return
        val now = System.currentTimeMillis()
        val duration = (choice.expiresAt - now).coerceAtMost(10_000)
        if (duration <= 0) return

        lastToken = choice.token
        shown = choice
        deadline = now + duration
        val alert = Alert.Builder(choice.token.hashCode(), CarText.create(choice.alertTitle), duration)
            .setSubtitle(CarText.create(choice.alertSubtitle))
            .addAction(Action.Builder().setTitle("Take").setOnClickListener {
                if (shown === choice && System.currentTimeMillis() < deadline) {
                    clear()
                    accept(choice)
                }
            }.build())
            .setCallback(object : AlertCallback {
                override fun onCancel(reason: Int) = forget(choice)
                override fun onDismiss() = forget(choice)
            })
            .build()
        main.postDelayed(expiry, duration)
        try {
            show(alert)
        } catch (_: HostException) {
            forget(choice)
        }
    }

    fun hide() {
        clear()
        lastToken = null
    }

    fun clear() {
        val choice = shown ?: return
        forget(choice)
        try {
            dismiss(choice.token.hashCode())
        } catch (_: HostException) {
            // The host may have gone away before the session's teardown reached us.
        }
    }

    private fun forget(choice: CarRouteChoice) {
        if (shown !== choice) return
        shown = null
        main.removeCallbacks(expiry)
    }
}
