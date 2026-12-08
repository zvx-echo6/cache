package com.happylittlellc.cache.connection

import android.content.Context
import android.net.wifi.WifiManager

/**
 * The Wi-Fi multicast lock Reticulum's local discovery needs, held by the process rather than by an activity: the connection
 * service keeps sharing running after the screen is gone, so the lock must outlive it and be let go only when Dart says so
 * ("co.cache/multicast" release), or when the process ends.
 */
object MulticastHold {
    private var lock: WifiManager.MulticastLock? = null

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
