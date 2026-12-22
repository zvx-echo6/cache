package com.happylittlellc.cache.connection

import android.content.Context
import android.net.wifi.WifiManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * The Wi-Fi multicast lock Reticulum's local discovery needs, held by the process rather than by an activity: the connection
 * service keeps sharing running after the screen is gone, so the lock must outlive it and be let go only when Dart says so
 * ("co.cache/multicast" release), or when the process ends.
 */
object MulticastHold {
    private var lock: WifiManager.MulticastLock? = null

    fun attach(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        MethodChannel(messenger, "co.cache/multicast").setMethodCallHandler { call, result ->
            when (call.method) {
                "acquire" -> result.success(runCatching { acquire(app) }.isSuccess)
                "release" -> {
                    release()
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    @Synchronized
    fun acquire(context: Context) {
        val held = lock
        if (held != null && held.isHeld) return
        val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        val made = wifi.createMulticastLock("cache-rns")
        made.setReferenceCounted(false)
        made.acquire()
        lock = made
    }

    @Synchronized
    fun release() {
        val held = lock
        if (held != null && held.isHeld) held.release()
        lock = null
    }
}
