package com.happylittlellc.cache.tracks

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.os.IBinder
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.happylittlellc.cache.OpenMaps
import com.happylittlellc.cache.R
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/** The engine owns the channel. Only permission prompts need an attached Activity. */
class TrackMotionPlugin : FlutterPlugin, ActivityAware, EventChannel.StreamHandler,
    MethodChannel.MethodCallHandler, PluginRegistry.RequestPermissionsResultListener {
    private lateinit var context: Context
    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel
    private var activityBinding: ActivityPluginBinding? = null
    private var prompt: MethodChannel.Result? = null
    private var sink: EventChannel.EventSink? = null
    private var epoch: Long? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, "co.cache/track_motion").also { it.setMethodCallHandler(this) }
        events = EventChannel(binding.binaryMessenger, "co.cache/track_motion_events").also { it.setStreamHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        onCancel(null)
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
    }

    private fun status(): String {
        val sensors = context.getSystemService(SensorManager::class.java)
        if (sensors.getDefaultSensor(Sensor.TYPE_STEP_COUNTER) == null) return "unavailable"
        if (Build.VERSION.SDK_INT < 29 || ContextCompat.checkSelfPermission(
                context, Manifest.permission.ACTIVITY_RECOGNITION
            ) == PackageManager.PERMISSION_GRANTED
        ) return "allowed"
        return "denied"
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> result.success(status())
            "authorize" -> authorize(result)
            "start" -> {
                val requested = call.argument<Number>("epoch")?.toLong()
                if (requested == null || status() != "allowed" || activityBinding == null) {
                    result.error("motion_unavailable", "Physical Activity access or the phone screen is unavailable", null)
                    return
                }
                try {
                    epoch = requested
                    TrackMotionService.start(context, requested)
                    result.success(null)
                } catch (_: IllegalStateException) {
                    stop()
                    result.error("motion_unavailable", "Open Cache to count steps", null)
                } catch (_: SecurityException) {
                    stop()
                    result.error("motion_unavailable", "Physical Activity access is unavailable", null)
                }
            }
            "stop" -> {
                stop()
                // Android's cumulative sensor has no historical query.
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun authorize(result: MethodChannel.Result) {
        val state = status()
        if (state != "denied" || Build.VERSION.SDK_INT < 29) {
            result.success(state)
            return
        }
        val current = activityBinding?.activity
        if (current == null || prompt != null) {
            result.success("denied")
            return
        }
        prompt = result
        current.requestPermissions(arrayOf(Manifest.permission.ACTIVITY_RECOGNITION), REQUEST)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray): Boolean {
        if (requestCode != REQUEST) return false
        val result = prompt ?: return false
        prompt = null
        result.success(status())
        return true
    }

    override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) {
        sink = eventSink
        TrackMotionService.deliver = { event ->
            if (event["epoch"] == epoch) sink?.success(event)
        }
    }

    override fun onCancel(arguments: Any?) {
        sink = null
        TrackMotionService.deliver = null
        stop()
    }

    private fun stop() {
        epoch = null
        TrackMotionService.stop()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addRequestPermissionsResultListener(this)
    }
    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        prompt?.success("denied")
        prompt = null
    }

    companion object {
        private const val REQUEST = 6288
    }
}

/**
 * The pinned location plugin declares and starts its own location type. Give
 * opted-in step counting a health service so the location service never needs
 * Physical Activity permission. This service is never sticky or auto-started.
 */
class TrackMotionService : Service(), SensorEventListener {
    private lateinit var sensors: SensorManager
    private var epoch: Long = -1
    private var startId = 0
    private var timeline: StepSensorTimeline? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        sensors = getSystemService(SensorManager::class.java)
        instance = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val requested = intent?.getLongExtra("epoch", -1) ?: -1L
        this.startId = startId
        try {
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "Walking pace count", NotificationManager.IMPORTANCE_LOW))
            val notice: Notification = NotificationCompat.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.ic_stat_cache)
                .setContentTitle("Counting walking steps")
                .setContentText("Open Cache to pause or stop")
                .setContentIntent(OpenMaps.pending(this, NOTIFICATION))
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .build()
            val type = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_HEALTH else 0
            ServiceCompat.startForeground(this, NOTIFICATION, notice, type)
            // Even a cancelled start must satisfy the foreground-service deadline.
            if (requested < 0 || requested != wantedEpoch) {
                if (wantedEpoch == null) stopCounting()
                return START_NOT_STICKY
            }
            sensors.unregisterListener(this)
            epoch = requested
            timeline = StepSensorTimeline(SystemClock.elapsedRealtimeNanos())
            val counter = sensors.getDefaultSensor(Sensor.TYPE_STEP_COUNTER)
            if (counter == null || !sensors.registerListener(this, counter, SensorManager.SENSOR_DELAY_NORMAL)) {
                fail(requested)
            }
        } catch (_: IllegalStateException) {
            fail(requested)
        } catch (_: SecurityException) {
            fail(requested)
        }
        return START_NOT_STICKY
    }

    private fun fail(requested: Long) {
        if (requested == wantedEpoch) {
            deliver?.invoke(mapOf("epoch" to requested, "error" to "Step sensor unavailable"))
            wantedEpoch = null
        }
        stopCounting()
    }

    private fun stopCounting() {
        sensors.unregisterListener(this)
        epoch = -1
        timeline = null
        if (startId != 0) stopSelfResult(startId)
    }

    override fun onSensorChanged(event: SensorEvent) {
        if (event.sensor.type != Sensor.TYPE_STEP_COUNTER || event.values.isEmpty()) return
        val steps = event.values[0]
        if (!steps.isFinite() || steps < 0) return
        val receivedAt = SystemClock.elapsedRealtimeNanos()
        val bootNanos = timeline?.record(event.timestamp, receivedAt) ?: return
        val age = (receivedAt - bootNanos) / 1_000_000
        deliver?.invoke(mapOf(
            "epoch" to epoch,
            "count" to steps.toLong(),
            "time_ms" to System.currentTimeMillis() - age,
            "boot_ms" to bootNanos / 1_000_000,
        ))
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit

    override fun onDestroy() {
        if (instance === this) instance = null
        sensors.unregisterListener(this)
        if (epoch >= 0) deliver?.invoke(mapOf("epoch" to epoch, "error" to "Step sensor stopped"))
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL = "cache_track_paces"
        private const val NOTIFICATION = 6288
        internal var deliver: ((Map<String, Any>) -> Unit)? = null
        private var instance: TrackMotionService? = null
        private var wantedEpoch: Long? = null

        internal fun start(context: Context, epoch: Long) {
            wantedEpoch = epoch
            ContextCompat.startForegroundService(context,
                Intent(context, TrackMotionService::class.java).putExtra("epoch", epoch))
        }

        internal fun stop() {
            wantedEpoch = null
            // A pending onStartCommand performs the promotion and stops itself.
            instance?.stopCounting()
        }
    }
}

/** The cumulative sensor can deliver its last cached count on registration. */
internal class StepSensorTimeline(private val registeredAt: Long) {
    private var previous: Long? = null
    private var lastBootTime = registeredAt

    fun record(timestamp: Long, receivedAt: Long): Long? {
        val last = previous
        if (last != null && timestamp <= last) return null
        previous = timestamp
        // Some devices report a sensor clock that differs from elapsed realtime.
        // Keep ordering on that clock and fall back to delivery time for clipping.
        val bootTime = when {
            last == null -> registeredAt
            timestamp in registeredAt..receivedAt && timestamp > lastBootTime -> timestamp
            else -> receivedAt
        }
        lastBootTime = bootTime
        return bootTime
    }
}
