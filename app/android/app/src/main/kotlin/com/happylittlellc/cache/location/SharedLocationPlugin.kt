package com.happylittlellc.cache.location

import android.annotation.SuppressLint
import android.app.NotificationChannel
import android.app.NotificationManager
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
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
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
        request = SharedLocationRequest.from(arguments)
        if (request == null) {
            setupFailed(ErrorCodes.errorWhileAcquiringPosition)
            return
        }
        try {
            bound = context.bindService(
                Intent(context, SharedLocationService::class.java), this, Context.BIND_AUTO_CREATE,
            )
            if (!bound) setupFailed(ErrorCodes.errorWhileAcquiringPosition)
        } catch (_: SecurityException) {
            setupFailed(ErrorCodes.permissionDenied)
        } catch (_: IllegalStateException) {
            setupFailed(ErrorCodes.errorWhileAcquiringPosition)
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
        service?.configure(activeRequest, activeSink::success, ::report, ::setupFailed)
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
    private val providers = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = replaceProvider()
    }

    internal class LocalBinder(val service: SharedLocationService) : Binder()

    override fun onBind(intent: Intent): IBinder = LocalBinder(this)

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
        onError: (ErrorCodes) -> Unit,
        onSetupError: (ErrorCodes) -> Unit,
    ) {
        try {
            showNotification(request)
            keepAwake(request.keepAwake)
            deliver = onFix
            error = onError
            setupError = onSetupError
            current = request
            replaceProvider()
        } catch (_: SecurityException) {
            onSetupError(ErrorCodes.permissionDenied)
        } catch (_: IllegalStateException) {
            onSetupError(ErrorCodes.errorWhileAcquiringPosition)
        }
    }

    private fun showNotification(request: SharedLocationRequest) {
        val manager = getSystemService(NotificationManager::class.java)
        // The pinned plugin used one ID for guidance and Groups. Reuse that
        // channel on upgrades so Android retains the person's preferences.
        val existing = manager.getNotificationChannel(CHANNEL) ?: manager.getNotificationChannel(LEGACY_CHANNEL)
        val channel = existing?.id ?: CHANNEL
        if (existing == null) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "Background location", NotificationManager.IMPORTANCE_LOW))
        }
        val notification = NotificationCompat.Builder(this, channel)
            .setSmallIcon(R.drawable.ic_stat_cache)
            .setContentTitle(request.title)
            .setContentText(request.text)
            .setContentIntent(OpenMaps.pending(this, NOTIFICATION))
            .setOngoing(request.ongoing)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .build()
        if (foreground) {
            manager.notify(NOTIFICATION, notification)
        } else {
            ServiceCompat.startForeground(this, NOTIFICATION, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION)
            foreground = true
        }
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
        val onFix: (Location) -> Unit = { if (generation == requestGeneration) deliver?.invoke(position(it)) }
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
        private const val CHANNEL = "cache_background_location"
        private const val LEGACY_CHANNEL = "geolocator_channel_01"
        private const val NOTIFICATION = 6290
    }
}
