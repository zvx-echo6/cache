package com.happylittlellc.cache.tracks

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.os.SystemClock
import androidx.core.content.ContextCompat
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
    private lateinit var sensors: SensorManager
    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel
    private var activityBinding: ActivityPluginBinding? = null
    private var prompt: MethodChannel.Result? = null
    private var sink: EventChannel.EventSink? = null
    private var counter: CounterRegistration? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        sensors = context.getSystemService(SensorManager::class.java)
        methods = MethodChannel(binding.binaryMessenger, "co.cache/track_motion").also { it.setMethodCallHandler(this) }
        events = EventChannel(binding.binaryMessenger, "co.cache/track_motion_events").also { it.setStreamHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        onCancel(null)
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
    }

    private fun status(): String {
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
                if (requested == null || status() != "allowed") {
                    result.error("motion_unavailable", "Physical Activity access or the step sensor is unavailable", null)
                    return
                }
                try {
                    if (start(requested)) {
                        result.success(null)
                    } else {
                        stop()
                        result.error("motion_unavailable", "The step sensor could not start", null)
                    }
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
        counter?.readings?.flush(eventSink::success)
    }

    override fun onCancel(arguments: Any?) {
        sink = null
        stop()
    }

    private fun start(epoch: Long): Boolean {
        stop()
        val sensor = sensors.getDefaultSensor(Sensor.TYPE_STEP_COUNTER) ?: return false
        val registration = CounterRegistration(epoch)
        counter = registration
        return sensors.registerListener(registration, sensor, SensorManager.SENSOR_DELAY_NORMAL)
    }

    private fun stop() {
        val registration = counter ?: return
        counter = null
        sensors.unregisterListener(registration)
    }

    // The shared engine survives Activity loss. During recording its location
    // service keeps the process alive, and the registered sensor can report a
    // cumulative count when the phone wakes.
    private inner class CounterRegistration(epoch: Long) : SensorEventListener {
        val readings = StepCounterReadings(epoch, SystemClock.elapsedRealtimeNanos())

        override fun onSensorChanged(event: SensorEvent) {
            if (counter !== this || event.sensor.type != Sensor.TYPE_STEP_COUNTER || event.values.isEmpty()) return
            readings.add(
                event.values[0], event.timestamp, SystemClock.elapsedRealtimeNanos(),
                System.currentTimeMillis(), sink?.let { it::success },
            )
        }

        override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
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

internal class StepCounterReadings(private val epoch: Long, registeredAt: Long) {
    private val timeline = StepSensorTimeline(registeredAt)
    private var pendingBaseline: Map<String, Long>? = null
    private var pendingLatest: Map<String, Long>? = null

    fun add(count: Float, timestamp: Long, receivedAt: Long, wallTimeMs: Long, emit: ((Map<String, Long>) -> Unit)?) {
        if (!count.isFinite() || count < 0) return
        val bootNanos = timeline.record(timestamp, receivedAt) ?: return
        val reading = mapOf(
            "epoch" to epoch,
            "count" to count.toLong(),
            "time_ms" to wallTimeMs - (receivedAt - bootNanos) / 1_000_000,
            "boot_ms" to bootNanos / 1_000_000,
        )
        // The method and event channels can attach in either order. Keep the
        // baseline and newest cumulative count until the event channel is ready.
        if (emit != null) {
            emit(reading)
        } else if (pendingBaseline == null) {
            pendingBaseline = reading
        } else {
            pendingLatest = reading
        }
    }

    fun flush(emit: (Map<String, Long>) -> Unit) {
        pendingBaseline?.let(emit)
        pendingLatest?.let(emit)
        pendingBaseline = null
        pendingLatest = null
    }
}
