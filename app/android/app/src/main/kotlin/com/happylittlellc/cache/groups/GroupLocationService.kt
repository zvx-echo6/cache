package com.happylittlellc.cache.groups

import android.Manifest
import android.annotation.SuppressLint
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.location.Location
import android.location.LocationManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import androidx.core.location.LocationListenerCompat
import androidx.core.location.LocationManagerCompat
import androidx.core.location.LocationRequestCompat
import com.happylittlellc.cache.R
import com.happylittlellc.cache.car.SharedEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean

/** The group stream has its own provider registration, independent of map and guidance subscriptions. */
class GroupLocationService : Service(), LocationListenerCompat {
    private val locations by lazy { getSystemService(LocationManager::class.java) }
    private val alarms by lazy { getSystemService(AlarmManager::class.java) }
    private val power by lazy { getSystemService(PowerManager::class.java) }
    private val sendLock by lazy {
        power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "$packageName:group-location-send").apply {
            setReferenceCounted(false)
        }
    }
    private val heartbeat by lazy {
        PendingIntent.getBroadcast(
            this, NOTIFICATION_ID, Intent(this, GroupLocationHeartbeatReceiver::class.java),
            PendingIntent.FLAG_IMMUTABLE
        )
    }
    private var provider: String? = null
    private val main = Handler(Looper.getMainLooper())
    private val restoreDeadline = Runnable {
        if (sink == null) {
            if (GroupLocationRestartReceiver.wanted(this)) deferStart(this)
            stopSelf()
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val restoring = intent?.action == GroupLocationRestartReceiver.RESTORE
        if (!hasAlwaysPermission(this)) {
            // A grant may disappear after startForegroundService. Complete the foreground handshake
            // without a location service type, which Android 14+ would reject without the grant.
            val type = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE else 0
            try {
                ServiceCompat.startForeground(this, NOTIFICATION_ID, notification(this, resume = true), type)
            } catch (e: RuntimeException) {
                Log.w(TAG, "Android declined the foreground handoff", e)
            }
            fail("Location permission changed")
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification(this), ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION)
            active = this
            if (restoring) {
                main.removeCallbacks(restoreDeadline)
                main.postDelayed(restoreDeadline, RESTORE_TIMEOUT_MS)
                SharedEngine.forBackgroundSharing(this)
            }
            startUpdates()
        } catch (e: RuntimeException) {
            Log.w(TAG, "Location foreground service could not start", e)
            deferStart(this)
            failUntilResumed()
            stopSelf()
        }
        return START_NOT_STICKY
    }

    @SuppressLint("MissingPermission")
    private fun startUpdates() {
        if (sink == null) return
        main.removeCallbacks(restoreDeadline)
        if (provider != null) return
        if (!hasAlwaysPermission(this)) {
            fail("Location permission changed")
            return
        }
        val enabled = locations.getProviders(true)
        val selected = when {
            Build.VERSION.SDK_INT >= 31 && LocationManager.FUSED_PROVIDER in enabled -> LocationManager.FUSED_PROVIDER
            hasFinePermission(this) && LocationManager.GPS_PROVIDER in enabled -> LocationManager.GPS_PROVIDER
            LocationManager.NETWORK_PROVIDER in enabled -> LocationManager.NETWORK_PROVIDER
            else -> {
                fail("Phone location is unavailable")
                return
            }
        }
        try {
            val request = LocationRequestCompat.Builder(FIX_INTERVAL_MS)
                .setQuality(LocationRequestCompat.QUALITY_HIGH_ACCURACY)
                .setMinUpdateIntervalMillis(FIX_INTERVAL_MS)
                .setMinUpdateDistanceMeters(100f)
                .build()
            LocationManagerCompat.requestLocationUpdates(locations, selected, request, this, Looper.getMainLooper())
            provider = selected
            getSystemService(NotificationManager::class.java).cancel(RESUME_NOTIFICATION_ID)
            scheduleHeartbeat()
        } catch (e: RuntimeException) {
            Log.w(TAG, "Location updates could not start", e)
            fail("Location updates could not start")
        }
    }

    private fun stopUpdates() {
        if (provider != null) LocationManagerCompat.removeUpdates(locations, this)
        provider = null
        alarms.cancel(heartbeat)
    }

    override fun onLocationChanged(location: Location) {
        if (provider == null || sink == null) return
        keepAwakeForSend()
        sink?.success(mapOf(
            "latitude" to location.latitude, "longitude" to location.longitude,
            "accuracy" to location.accuracy.toDouble(), "timestamp" to location.time
        ))
    }

    override fun onProviderDisabled(provider: String) {
        if (this.provider != provider) return
        stopUpdates()
        fail("The location provider was turned off")
    }

    private fun keepAwakeForSend() {
        if (!power.isInteractive) sendLock.acquire(SEND_WINDOW_MS)
    }

    private fun scheduleHeartbeat() {
        alarms.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, SystemClock.elapsedRealtime() + HEARTBEAT_MS, heartbeat)
    }

    private fun onHeartbeat() {
        if (provider == null || sink == null) return
        scheduleHeartbeat()
        keepAwakeForSend()
        Log.d(TAG, "Group location heartbeat delivered")
        sink?.success("heartbeat")
    }

    override fun onDestroy() {
        main.removeCallbacks(restoreDeadline)
        if (active === this) active = null
        stopUpdates()
        if (sendLock.isHeld) sendLock.release()
        fail("The location service ended")
        super.onDestroy()
    }

    companion object {
        private const val TAG = "CacheGroupLocation"
        private const val CHANNEL = "group-location"
        private const val NOTIFICATION_ID = 7427
        private const val RESUME_NOTIFICATION_ID = 7428
        private const val FIX_INTERVAL_MS = 30_000L
        private const val SEND_WINDOW_MS = 8_000L
        private const val HEARTBEAT_MS = 15 * 60_000L
        private const val RESTORE_TIMEOUT_MS = 30_000L
        private var sink: EventChannel.EventSink? = null
        private var active: GroupLocationService? = null
        private val resumeRequired = AtomicBoolean(false)
        val running get() = active != null
        internal val waitingForResume get() = resumeRequired.get()

        internal fun cacheResumed() {
            resumeRequired.set(false)
        }

        internal fun hasAlwaysPermission(context: Context): Boolean =
            (hasFinePermission(context) || granted(context, Manifest.permission.ACCESS_COARSE_LOCATION)) &&
                (Build.VERSION.SDK_INT < 29 || granted(context, Manifest.permission.ACCESS_BACKGROUND_LOCATION))

        private fun hasFinePermission(context: Context): Boolean = granted(context, Manifest.permission.ACCESS_FINE_LOCATION)
        private fun granted(context: Context, permission: String): Boolean =
            ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED

        private fun fail(message: String) {
            sink?.error("group_location_unavailable", message, null)
        }

        private fun failUntilResumed() {
            sink?.error("group_location_resume_needed", "Open Cache to resume location sharing", null)
        }

        internal fun dispatchHeartbeat() {
            active?.onHeartbeat()
        }

        fun attach(context: Context, messenger: BinaryMessenger) {
            val app = context.applicationContext
            EventChannel(messenger, "co.cache/group_location_events").setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    sink = events
                    val service = active
                    if (waitingForResume) {
                        failUntilResumed()
                    } else if (service != null) {
                        service.startUpdates()
                    } else {
                        try {
                            ContextCompat.startForegroundService(app, Intent(app, GroupLocationService::class.java))
                        } catch (e: RuntimeException) {
                            Log.w(TAG, "Location service launch was declined", e)
                            deferStart(app)
                            failUntilResumed()
                        }
                    }
                }

                override fun onCancel(arguments: Any?) {
                    sink = null
                    active?.stopUpdates()
                }
            })
            MethodChannel(messenger, "co.cache/group_location").setMethodCallHandler { call, result ->
                when (call.method) {
                    "stop" -> {
                        app.stopService(Intent(app, GroupLocationService::class.java))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        internal fun deferStart(context: Context) {
            if (resumeRequired.compareAndSet(false, true)) notifyResumeNeeded(context)
        }

        private fun notifyResumeNeeded(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java)
            if (!manager.areNotificationsEnabled()) return
            try {
                manager.notify(RESUME_NOTIFICATION_ID, notification(context, resume = true))
            } catch (e: SecurityException) {
                Log.i(TAG, "Notification permission is unavailable for the sharing resume notice", e)
            }
        }

        private fun notification(context: Context, resume: Boolean = false): Notification {
            val manager = context.getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "Location sharing", NotificationManager.IMPORTANCE_LOW))
            val open = context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
                PendingIntent.getActivity(context, NOTIFICATION_ID, it, PendingIntent.FLAG_IMMUTABLE)
            }
            return NotificationCompat.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_stat_cache)
                .setContentTitle(if (resume) "Open Cache to resume location sharing" else "Sharing your location")
                .setContentText(if (resume) "Android could not restart location sharing with your groups." else "Cache shares where you are with your groups. Turn it off in the group.")
                .setOngoing(!resume)
                .setAutoCancel(resume)
                .setSilent(true)
                .setContentIntent(open)
                .build()
        }
    }
}

/** Wakes the running service under Doze. A late alarm cannot start a new service. */
class GroupLocationHeartbeatReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        GroupLocationService.dispatchHeartbeat()
    }
}
