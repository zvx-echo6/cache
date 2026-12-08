package com.happylittlellc.cache.connection

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.happylittlellc.cache.R

/**
 * Keeps Cache running while it is in the background, so its connections to the linked devices stay up (Reticulum over the
 * relay, Wi-Fi and Bluetooth). Without a foreground service Android stops giving a background app the network a few seconds
 * after it leaves the front (Pixel, 2026-12-07: two links closed 6 s after "App: to the back", nothing synced for 60 s).
 *
 * Dart (lib/platform/connection_keep.dart) starts it while sharing runs with at least one linked device, and stops it when sharing
 * turns off or the last device is unlinked. It does nothing else: the sharing engine, the Wi-Fi multicast lock and the Bluetooth
 * session keep running in the app's process, which this keeps alive. It stops with the task (the default: no stopWithTask
 * attribute), and is not restarted if Android ends it (START_NOT_STICKY): the app starts it again when it next runs sharing.
 *
 * THE FOREGROUND TYPE is not written here: startForeground uses the type the manifest declares for this service. To change it,
 * change this service's android:foregroundServiceType and the matching FOREGROUND_SERVICE_* permission in AndroidManifest.xml
 * (the two lines sit together there), and nothing else in the app.
 */
class ConnectionKeepService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            ensureChannel(this)
            val type = packageManager.getServiceInfo(ComponentName(this, ConnectionKeepService::class.java), 0).foregroundServiceType
            ServiceCompat.startForeground(this, ID, notification(this), type)
        } catch (e: Exception) {
            // not allowed now (started from the background, or the type's permission is missing): nothing is kept, sharing carries on in front
            Log.w(TAG, "the connection service could not start", e)
            stopSelf()
            return START_NOT_STICKY
        }
        running = true
        return START_NOT_STICKY
    }

    /** Android 15 limits some types (dataSync) to six hours a day: the service stops, and the app starts it again with its next run. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        stopSelf()
    }

    override fun onDestroy() {
        running = false
        super.onDestroy()
    }

    companion object {
        private const val TAG = "ConnectionKeep"
        const val CHANNEL = "connection-keep"
        const val ID = 7420

        // The words (owner's, 2026-12-07).
        const val CHANNEL_NAME = "Device connection"
        const val TITLE = "Cache is connected to your devices"
        const val TEXT = "Keeps your linked devices in sync while Cache is in the background."

        @Volatile
        var running = false
            private set

        fun ensureChannel(context: Context) {
            val ch = NotificationChannel(CHANNEL, CHANNEL_NAME, NotificationManager.IMPORTANCE_LOW)
            ch.setSound(null, null)
            ch.enableVibration(false)
            ch.setShowBadge(false)
            (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).createNotificationChannel(ch)
        }

        fun notification(context: Context): Notification {
            val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
            val open = launch?.let {
                PendingIntent.getActivity(context, 7421, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            }
            return NotificationCompat.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_stat_cache)
                .setContentTitle(TITLE)
                .setContentText(TEXT)
                .setOngoing(true)
                .setSilent(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setCategory(NotificationCompat.CATEGORY_SERVICE)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .setContentIntent(open)
                .build()
        }

        /** Starts the service (false when Android refuses, for instance from the background). */
        fun start(context: Context): Boolean = try {
            ContextCompat.startForegroundService(context, Intent(context, ConnectionKeepService::class.java))
            true
        } catch (e: Exception) {
            Log.w(TAG, "the connection service could not be started", e)
            false
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, ConnectionKeepService::class.java))
        }
    }
}
