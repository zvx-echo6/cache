package com.happylittlellc.cache.groups

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.happylittlellc.cache.R
import com.happylittlellc.cache.location.SharedLocationService
import java.util.concurrent.atomic.AtomicBoolean

/** Group-specific restore policy for the service that owns the shared location stream. */
internal object GroupLocationRestore {
    private const val RESUME_NOTIFICATION_ID = 7428
    private const val CHANNEL = "group-location"
    private val resumeRequired = AtomicBoolean(false)
    val waitingForResume get() = resumeRequired.get()

    fun cacheResumed() {
        resumeRequired.set(false)
    }

    fun hasAlwaysPermission(context: Context): Boolean =
        (granted(context, Manifest.permission.ACCESS_FINE_LOCATION) || granted(context, Manifest.permission.ACCESS_COARSE_LOCATION)) &&
            (Build.VERSION.SDK_INT < 29 || granted(context, Manifest.permission.ACCESS_BACKGROUND_LOCATION))

    private fun granted(context: Context, permission: String): Boolean =
        ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED

    fun clearNotice(context: Context) {
        context.getSystemService(NotificationManager::class.java).cancel(RESUME_NOTIFICATION_ID)
    }

    fun deferStart(context: Context) {
        if (!resumeRequired.compareAndSet(false, true)) return
        val manager = context.getSystemService(NotificationManager::class.java)
        if (!manager.areNotificationsEnabled()) return
        try {
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "Location sharing", NotificationManager.IMPORTANCE_LOW))
            val open = context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
                PendingIntent.getActivity(context, RESUME_NOTIFICATION_ID, it, PendingIntent.FLAG_IMMUTABLE)
            }
            manager.notify(RESUME_NOTIFICATION_ID, NotificationCompat.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_stat_cache)
                .setContentTitle("Open Cache to resume location sharing")
                .setContentText("Android could not restart location sharing with your groups.")
                .setContentIntent(open)
                .setAutoCancel(true)
                .setSilent(true)
                .build())
        } catch (e: SecurityException) {
            Log.i("CacheGroupLocation", "Notification permission is unavailable for the sharing resume notice", e)
        }
    }
}

/** A late alarm cannot create a provider or start a new service. */
class GroupLocationHeartbeatReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        SharedLocationService.dispatchGroupHeartbeat()
    }
}
