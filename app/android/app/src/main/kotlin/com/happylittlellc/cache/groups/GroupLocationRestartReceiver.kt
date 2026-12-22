package com.happylittlellc.cache.groups

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import androidx.core.content.ContextCompat
import com.happylittlellc.cache.location.SharedLocationService
import org.json.JSONObject
import java.io.File

/** Reads the existing settings, including on the first upgrade from an older Cache. */
class GroupLocationRestartReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED && intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val app = context.applicationContext
        if (GroupLocationRestore.waitingForResume || !GroupLocationRestore.hasAlwaysPermission(app)) return
        val receipt = goAsync()
        Thread({
            try {
                if (wanted(app)) {
                    ContextCompat.startForegroundService(app, Intent(app, SharedLocationService::class.java).setAction(RESTORE))
                }
            } catch (e: RuntimeException) {
                Log.w(TAG, "Android declined to restore location sharing", e)
                GroupLocationRestore.deferStart(app)
            } finally {
                receipt.finish()
            }
        }, "Cache group sharing restore").start()
    }

    companion object {
        internal const val RESTORE = "co.cache.groups.RESTORE"
        private const val TAG = "CacheGroupLocation"

        internal fun wanted(context: Context): Boolean = try {
            // PathProvider's Android application support directory.
            val root = context.filesDir
            val sharing = JSONObject(File(root, "sharing.json").readText())
            val layout = File(root, "layout.json").takeIf { it.exists() }?.let { JSONObject(it.readText()) }
            val groups = JSONObject(File(root, "sync/groups.json").readText())
            hasOptedInGroup(sharing, layout, groups, System.currentTimeMillis() / 1000)
        } catch (_: Exception) {
            false
        }

        internal fun hasOptedInGroup(sharing: JSONObject, layout: JSONObject?, groups: JSONObject, now: Long): Boolean {
            if (sharing.opt("enabled") != true || groups.opt("off") == true || groups.paused(now)) return false
            if (layout?.has("modulesOn") == true) {
                val modules = layout.optJSONArray("modulesOn") ?: return false
                if ((0 until modules.length()).none { modules.optString(it) == "groups" }) return false
            }
            val all = groups.optJSONArray("groups") ?: return false
            return (0 until all.length()).any {
                val location = all.optJSONObject(it)?.optJSONObject("location")
                location != null && location.opt("on") == true && location.opt("background") == true && !location.paused(now)
            }
        }

        // Rust uses an unsigned 64-bit value for an indefinite pause. Treat it as future even beyond Long.MAX_VALUE.
        private fun JSONObject.paused(now: Long): Boolean = optDouble("paused_until", 0.0) > now.toDouble()
    }
}
