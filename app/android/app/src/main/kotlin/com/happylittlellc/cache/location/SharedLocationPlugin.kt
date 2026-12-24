package com.happylittlellc.cache.location

import android.annotation.SuppressLint
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.ServiceConnection
import android.content.pm.ServiceInfo
import android.location.Location
import android.location.LocationManager
import android.os.Binder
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
import androidx.core.location.LocationManagerCompat
import com.baseflow.geolocator.errors.ErrorCodes
import com.baseflow.geolocator.location.GeolocationManager
import com.baseflow.geolocator.location.LocationAccuracy
import com.baseflow.geolocator.location.LocationMapper
import com.baseflow.geolocator.location.LocationOptions
import com.baseflow.geolocator.location.NmeaClient
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.android.gms.location.LocationCallback
import com.google.android.gms.location.LocationRequest
import com.google.android.gms.location.LocationResult
import com.google.android.gms.location.LocationServices
import com.google.android.gms.location.Priority
import com.happylittlellc.cache.OpenMaps
import com.happylittlellc.cache.R
import com.happylittlellc.cache.car.SharedEngine
import com.happylittlellc.cache.groups.GroupLocationHeartbeatReceiver
import com.happylittlellc.cache.groups.GroupLocationRestartReceiver
import com.happylittlellc.cache.groups.GroupLocationRestore
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/** One engine-bound service across Activity and request changes. */
class SharedLocationPlugin : FlutterPlugin, EventChannel.StreamHandler, ServiceConnection {
    private lateinit var context: Context
    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel
    private var sink: EventChannel.EventSink? = null
    private var request: SharedLocationRequest? = null
    private var service: SharedLocationService? = null
    private var bound = false
    private var startRetried = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, "co.cache/background_location")
        methods.setMethodCallHandler { call, result ->
            if (call.method != "update") {
                result.notImplemented()
            } else {
                val next = SharedLocationRequest.from(call.arguments)
                if (sink == null || next == null) {
                    result.success(false)
                } else {
                    request = next
                    startRetried = false
                    configure()
                    result.success(true)
                }
            }
        }
        events = EventChannel(binding.binaryMessenger, "co.cache/background_location_events")
        events.setStreamHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        onCancel(null)
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
    }

    override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) {
        sink = eventSink
        startRetried = false
        request = SharedLocationRequest.from(arguments)
        if (request == null) {
            setupFailed(ErrorCodes.errorWhileAcquiringPosition)
            return
        }
        if (request?.groupSharing == true && GroupLocationRestore.waitingForResume) {
            groupStartRefused()
            return
        }
        bindToService()
    }

    private fun bindToService() {
        try {
            bound = context.bindService(
                Intent(context, SharedLocationService::class.java), this, Context.BIND_AUTO_CREATE,
            )
            if (!bound) setupFailed(ErrorCodes.errorWhileAcquiringPosition)
        } catch (_: SecurityException) {
            if (request?.groupSharing == true) groupStartRefused() else setupFailed(ErrorCodes.permissionDenied)
        } catch (_: IllegalStateException) {
            if (request?.groupSharing == true) groupStartRefused() else setupFailed(ErrorCodes.errorWhileAcquiringPosition)
        }
    }

    override fun onCancel(arguments: Any?) {
        sink = null
        request = null
        service?.release()
        service = null
        if (bound) {
            bound = false
            context.unbindService(this)
        }
    }

    override fun onServiceConnected(name: ComponentName, binder: IBinder) {
        if (sink == null) return
        service = (binder as SharedLocationService.LocalBinder).service
        configure()
    }

    override fun onServiceDisconnected(name: ComponentName) = disconnected()
    override fun onBindingDied(name: ComponentName) = disconnected()
    override fun onNullBinding(name: ComponentName) = disconnected()

    private fun disconnected() {
        val ended = sink
        service = null
        onCancel(null)
        ended?.endOfStream()
    }

    private fun configure() {
        val activeSink = sink ?: return
        val activeRequest = request ?: return
        service?.configure(activeRequest, activeSink::success, { activeSink.success("groupHeartbeat") }, ::report, ::setupFailed, ::groupStartRefused)
    }

    private fun groupStartRefused() {
        when (GroupLocationRestore.onStartRefused(context, startRetried)) {
            GroupLocationRestore.Refusal.RETRY -> {
                // Cache is in front, so Android allows the start: try once more right away.
                startRetried = true
                if (service != null) configure() else bindToService()
            }
            // In front and still refused: a normal error; no notice, nothing waits for a resume that will not come.
            GroupLocationRestore.Refusal.FAIL -> setupFailed(ErrorCodes.errorWhileAcquiringPosition)
            GroupLocationRestore.Refusal.DEFER -> {
                val failed = sink
                failed?.error("group_location_resume_needed", "Open Cache to resume location sharing", null)
                onCancel(null)
                failed?.endOfStream()
            }
        }
    }

    private fun report(error: ErrorCodes) {
        sink?.error(error.toString(), error.toDescription(), null)
    }

    private fun setupFailed(error: ErrorCodes) {
        report(error)
        // Location being off is handled by the mode receiver. A request that
        // could not start has no provider callbacks and needs a fresh stream.
        if (error == ErrorCodes.locationServicesDisabled) return
        val failed = sink
        onCancel(null)
        failed?.endOfStream()
    }
}

internal data class SharedLocationRequest(
    val options: LocationOptions,
    val forceFramework: Boolean,
    val title: String,
    val text: String,
    val ongoing: Boolean,
    val keepAwake: Boolean,
    val groupSharing: Boolean = false,
) {
    companion object {
        @Suppress("UNCHECKED_CAST")
        fun from(arguments: Any?): SharedLocationRequest? {
            val raw = arguments as? Map<String, Any?> ?: return null
            val notification = raw["foregroundNotificationConfig"] as? Map<*, *> ?: return null
            return SharedLocationRequest(
                LocationOptions.parseArguments(raw), raw["forceLocationManager"] == true,
                notification["notificationTitle"] as String,
                notification["notificationText"] as String,
                notification["setOngoing"] == true, notification["enableWakeLock"] == true,
                raw["groupSharing"] == true,
            )
        }
    }
}

/** Keeps the location FGS alive while replacing the provider request in place. */
class SharedLocationService : Service() {
    private var foreground = false
    private var wakeLock: PowerManager.WakeLock? = null
    private var stopProvider: (() -> Unit)? = null
    private var current: SharedLocationRequest? = null
    private var deliver: ((Map<String, Any>) -> Unit)? = null
    private var error: ((ErrorCodes) -> Unit)? = null
    private var setupError: ((ErrorCodes) -> Unit)? = null
    private var generation = 0
    private val locationManager by lazy { getSystemService(LocationManager::class.java) }
    private val alarms by lazy { getSystemService(AlarmManager::class.java) }
    private val power by lazy { getSystemService(PowerManager::class.java) }
    private val main = Handler(Looper.getMainLooper())
    private var restorePending = false
    private var startedForRestore = false
    private var heartbeatArmed = false
    private var onGroupHeartbeat: (() -> Unit)? = null
    private var groupWakeLock: PowerManager.WakeLock? = null
    private val heartbeat by lazy {
        PendingIntent.getBroadcast(this, NOTIFICATION, Intent(this, GroupLocationHeartbeatReceiver::class.java), PendingIntent.FLAG_IMMUTABLE)
    }
    private val restoreDeadline = Runnable {
        if (restorePending) {
            restorePending = false
            if (GroupLocationRestartReceiver.wanted(this)) GroupLocationRestore.deferStart(this)
            stopSelf()
        }
    }
    private val providers = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = replaceProvider()
    }

    internal class LocalBinder(val service: SharedLocationService) : Binder()

    override fun onBind(intent: Intent): IBinder = LocalBinder(this)

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action != GroupLocationRestartReceiver.RESTORE) return START_NOT_STICKY
        if (!GroupLocationRestore.hasAlwaysPermission(this)) {
            // Complete the launch handshake without accessing location if the grant changed after the broadcast.
            if (!foreground) {
                try {
                    val type = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE else 0
                    ServiceCompat.startForeground(this, NOTIFICATION, notification("Open Cache to resume location sharing", "", false), type)
                } catch (e: RuntimeException) {
                    Log.w(TAG, "Android declined the foreground handoff", e)
                }
            }
            stopSelf(startId)
            return START_NOT_STICKY
        }
        try {
            if (!foreground) showNotification("Sharing your location", "Cache shares where you are with your groups.", true)
            startedForRestore = true
            if (current?.groupSharing != true) {
                restorePending = true
                main.removeCallbacks(restoreDeadline)
                main.postDelayed(restoreDeadline, 30_000)
            }
            SharedEngine.forBackgroundSharing(this)
        } catch (e: RuntimeException) {
            Log.w(TAG, "Android declined to restore group location", e)
            GroupLocationRestore.deferStart(this)
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }

    override fun onCreate() {
        super.onCreate()
        ContextCompat.registerReceiver(this, providers, IntentFilter(LocationManager.MODE_CHANGED_ACTION),
            ContextCompat.RECEIVER_NOT_EXPORTED)
    }

    override fun onDestroy() {
        unregisterReceiver(providers)
        release()
        super.onDestroy()
    }

    internal fun configure(
        request: SharedLocationRequest,
        onFix: (Map<String, Any>) -> Unit,
        onHeartbeat: () -> Unit,
        onError: (ErrorCodes) -> Unit,
        onSetupError: (ErrorCodes) -> Unit,
        onStartRefused: () -> Unit,
    ) {
        try {
            showNotification(request.title, request.text, request.ongoing)
        } catch (_: SecurityException) {
            if (request.groupSharing) onStartRefused() else onSetupError(ErrorCodes.permissionDenied)
            return
        } catch (_: IllegalStateException) {
            if (request.groupSharing) onStartRefused() else onSetupError(ErrorCodes.errorWhileAcquiringPosition)
            return
        }
        try {
            keepAwake(request.keepAwake)
            deliver = onFix
            error = onError
            setupError = onSetupError
            current = request
            onGroupHeartbeat = onHeartbeat
            if (request.groupSharing) {
                restorePending = false
                main.removeCallbacks(restoreDeadline)
                GroupLocationRestore.clearNotice(this)
                if (!heartbeatArmed) scheduleGroupHeartbeat()
            } else {
                cancelGroupHeartbeat()
            }
            replaceProvider()
        } catch (_: SecurityException) {
            onSetupError(ErrorCodes.permissionDenied)
        } catch (_: IllegalStateException) {
            onSetupError(ErrorCodes.errorWhileAcquiringPosition)
        }
    }

    private fun notification(title: String, text: String, ongoing: Boolean): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        // The pinned plugin used one ID for guidance and Groups. Reuse that
        // channel on upgrades so Android retains the person's preferences.
        val existing = manager.getNotificationChannel(CHANNEL) ?: manager.getNotificationChannel(LEGACY_CHANNEL)
        val channel = existing?.id ?: CHANNEL
        if (existing == null) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "Background location", NotificationManager.IMPORTANCE_LOW))
        }
        return NotificationCompat.Builder(this, channel)
            .setSmallIcon(R.drawable.ic_stat_cache)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(OpenMaps.pending(this, NOTIFICATION))
            .setOngoing(ongoing)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .build()
    }

    private fun showNotification(title: String, text: String, ongoing: Boolean) {
        val notification = notification(title, text, ongoing)
        if (foreground) {
            getSystemService(NotificationManager::class.java).notify(NOTIFICATION, notification)
        } else {
            ServiceCompat.startForeground(this, NOTIFICATION, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION)
            foreground = true
            active = this
        }
    }

    private fun scheduleGroupHeartbeat() {
        alarms.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, SystemClock.elapsedRealtime() + 15 * 60_000L, heartbeat)
        heartbeatArmed = true
    }

    private fun cancelGroupHeartbeat() {
        if (heartbeatArmed) alarms.cancel(heartbeat)
        heartbeatArmed = false
        groupWakeLock?.let { if (it.isHeld) it.release() }
        groupWakeLock = null
    }

    @SuppressLint("WakelockTimeout")
    private fun keepAwakeForGroup() {
        if (current?.groupSharing != true || power.isInteractive) return
        val lock = groupWakeLock ?: power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "$packageName:group-location-send").apply {
            setReferenceCounted(false)
            groupWakeLock = this
        }
        lock.acquire(8_000)
    }

    private fun groupHeartbeat() {
        if (!heartbeatArmed || current?.groupSharing != true) return
        scheduleGroupHeartbeat()
        keepAwakeForGroup()
        onGroupHeartbeat?.invoke()
    }

    @SuppressLint("WakelockTimeout")
    private fun keepAwake(needed: Boolean) {
        if (!needed) {
            wakeLock?.release()
            wakeLock = null
        } else if (wakeLock == null) {
            wakeLock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Cache:GuidanceLocation").apply {
                    setReferenceCounted(false)
                    acquire()
                }
        }
    }

    private fun replaceProvider() {
        val request = current ?: return
        val requestGeneration = ++generation
        stopProvider?.invoke()
        stopProvider = null
        if (!LocationManagerCompat.isLocationEnabled(locationManager)) {
            error?.invoke(ErrorCodes.locationServicesDisabled)
            return
        }
        val onFix: (Location) -> Unit = {
            if (generation == requestGeneration) {
                keepAwakeForGroup()
                deliver?.invoke(position(it))
            }
        }
        val onError: (ErrorCodes) -> Unit = { if (generation == requestGeneration) error?.invoke(it) }
        val onSetupError: (ErrorCodes) -> Unit = { if (generation == requestGeneration) setupError?.invoke(it) }
        try {
            if (!request.forceFramework &&
                GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(this) == ConnectionResult.SUCCESS) {
                startFused(request.options, onFix, onSetupError)
            } else {
                val manager = GeolocationManager.getInstance()
                val client = manager.createLocationClient(applicationContext, true, request.options)
                stopProvider = { manager.stopPositionUpdates(client) }
                manager.startPositionUpdates(client, null, { if (it != null) onFix(it) }, onError)
            }
        } catch (_: SecurityException) {
            onSetupError(ErrorCodes.permissionDenied)
        } catch (_: IllegalArgumentException) {
            onSetupError(ErrorCodes.errorWhileAcquiringPosition)
        }
    }

    @SuppressLint("MissingPermission")
    private fun startFused(options: LocationOptions, fix: (Location) -> Unit, failure: (ErrorCodes) -> Unit) {
        val fused = LocationServices.getFusedLocationProviderClient(this)
        val priority = when (options.accuracy) {
            LocationAccuracy.lowest -> Priority.PRIORITY_PASSIVE
            LocationAccuracy.low -> Priority.PRIORITY_LOW_POWER
            LocationAccuracy.medium -> Priority.PRIORITY_BALANCED_POWER_ACCURACY
            else -> Priority.PRIORITY_HIGH_ACCURACY
        }
        val request = LocationRequest.Builder(priority, options.timeInterval)
            .setMinUpdateIntervalMillis(options.timeInterval)
            .setMinUpdateDistanceMeters(options.distanceFilter.toFloat())
            .apply { options.maxUpdateAgeMillis?.let { setMaxUpdateAgeMillis(it) } }
            .build()
        val nmea = NmeaClient(this, options)
        val callback = object : LocationCallback() {
            override fun onLocationResult(result: LocationResult) {
                val location = result.lastLocation ?: return
                nmea.enrichExtrasWithNmea(location)
                fix(location)
            }
        }
        stopProvider = {
            fused.removeLocationUpdates(callback)
            nmea.stop()
        }
        nmea.start()
        fused.requestLocationUpdates(request, callback, Looper.getMainLooper()).addOnFailureListener {
            failure(if (it is SecurityException) ErrorCodes.permissionDenied else ErrorCodes.errorWhileAcquiringPosition)
        }
    }

    internal fun release() {
        generation++
        current = null
        onGroupHeartbeat = null
        restorePending = false
        main.removeCallbacks(restoreDeadline)
        cancelGroupHeartbeat()
        deliver = null
        error = null
        setupError = null
        stopProvider?.invoke()
        stopProvider = null
        keepAwake(false)
        if (foreground) {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            foreground = false
        }
        if (active === this) active = null
        if (startedForRestore) {
            startedForRestore = false
            stopSelf()
        }
    }

    private fun position(location: Location): Map<String, Any> {
        val fix = LocationMapper.toHashMap(location)
        val nmeaHeight = location.extras?.takeIf { it.containsKey(NmeaClient.NMEA_ALTITUDE_EXTRA) }
            ?.getDouble(NmeaClient.NMEA_ALTITUDE_EXTRA)
        when {
            Build.VERSION.SDK_INT >= 34 && location.hasMslAltitude() -> {
                fix["altitude"] = location.mslAltitudeMeters
                if (location.hasMslAltitudeAccuracy()) fix["altitude_accuracy"] = location.mslAltitudeAccuracyMeters
                fix["height_reference"] = "msl"
            }
            nmeaHeight?.isFinite() == true -> fix["height_reference"] = "msl"
            location.hasAltitude() -> {
                fix["altitude"] = location.altitude
                fix["height_reference"] = "ellipsoid"
            }
        }
        return fix
    }

    companion object {
        private const val TAG = "CacheGroupLocation"
        private const val CHANNEL = "cache_background_location"
        private const val LEGACY_CHANNEL = "geolocator_channel_01"
        private const val NOTIFICATION = 6290
        private var active: SharedLocationService? = null
        internal val groupSharingRunning get() = active?.let { it.restorePending || it.current?.groupSharing == true } == true

        internal fun dispatchGroupHeartbeat() {
            active?.groupHeartbeat()
        }
    }
}
