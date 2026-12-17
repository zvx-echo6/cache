package com.happylittlellc.cache.car

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The car side of the `co.cache/car` channel (lib/car/car_bridge.dart is the other side).
 *
 * Dart pushes the trip (`trip`), the route line (`route`), that the map style changed (`styleChanged`), short notices (`notice`)
 * and spoken prompts (`prompt`, `promptStop`), and the phone map's pins (`pins`, held by CarPins). The car asks Dart for places, directions, start and stop, through [call].
 * Main thread only, as the Car App Library and Flutter channels both are.
 */
object CarLink {
    interface Listener {
        fun onTrip(trip: CarTrip) {}
        fun onRoute(geojson: String, bounds: DoubleArray?) {}
        fun onStyleChanged() {}
        fun onNotice(text: String) {}
        fun onDartReady() {}
        fun onSavedChanged() {}

        /** The phone map's pins changed (CarPins holds them). */
        fun onPins() {}

        /** A navigation request that reached the phone's activity while this car is connected ([NavIntent.fromPhone]). */
        fun onNavRequest(req: NavRequest) {}

        /** A voice search (`VIEW` of a `geo:` address) that reached the phone's activity while this car is connected. */
        fun onSearchRequest(search: GeoView.Search) {}

        /** A custom action that reached the phone's activity while this car is connected ([NavIntent.fromPhone]). */
        fun onCarAction(action: CarAction) {}
    }

    private var channel: MethodChannel? = null
    private val listeners = LinkedHashSet<Listener>()
    private val main = Handler(Looper.getMainLooper())

    /** Dart said hello: its handler is set and calls to it are answered. */
    var dartReady = false
        private set

    /** A car session is attached. */
    var carConnected = false
        private set
    internal var routeChoiceAlerts = false
        private set
    private var routeChoiceVisible = false

    var trip: CarTrip = CarTrip.EMPTY
        private set
    var routeGeoJson: String? = null
        private set
    var routeBounds: DoubleArray? = null
        private set

    /** Plays the prompts' audio focus; set by the car session. */
    var audio: CarAudio? = null

    /**
     * True from the moment the car side ended guidance ([stopGuidance]) until the phone has answered the stop. A trip the phone
     * sent before it heard the stop still says "guiding": it is read as ended, so the car does not start guidance again from it.
     */
    private var stopping = false

    fun attach(engine: FlutterEngine) {
        channel?.setMethodCallHandler(null)
        dartReady = false
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "co.cache/car").also {
            it.setMethodCallHandler { call, result -> handle(call, result) }
        }
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
        dartReady = false
    }

    fun addListener(l: Listener) {
        listeners.add(l)
    }

    fun removeListener(l: Listener) {
        listeners.remove(l)
    }

    fun setCarConnected(on: Boolean, supportsRouteChoiceAlerts: Boolean = false) {
        carConnected = on
        routeChoiceAlerts = on && supportsRouteChoiceAlerts
        if (!routeChoiceAlerts) routeChoiceVisible = false
        if (!on) {
            stopping = false
            trip = CarTrip.EMPTY
            routeGeoJson = null
            routeBounds = null
            CarPins.clear()
        }
        if (dartReady) channel?.invokeMethod("connected", connectionState("on"))
    }

    private fun connectionState(key: String) = buildMap {
        put(key, carConnected)
        if (routeChoiceAlerts) put("routeChoiceAlerts", true)
        if (routeChoiceVisible) put("routeChoiceVisible", true)
    }

    internal fun setRouteChoiceVisible(shown: Boolean) {
        val visible = shown && routeChoiceAlerts
        if (visible == routeChoiceVisible) return
        routeChoiceVisible = visible
        call("routeChoiceVisibility", mapOf("visible" to visible))
    }

    /**
     * Guidance ends from the car side (End route, or the host stopped Cache's navigation): the trip the car reads says so at
     * once, the route line goes, and the phone is asked to end its guidance. Nothing that depends on "guiding" waits for the
     * phone's answer.
     */
    /** Tells the phone how this car's screen carries the two extras ([CarExtrasClass.carries]): the phone shows them itself
     * when the car does not. Nothing is sent when the car goes; the phone forgets the word by itself then. */
    fun extras(carries: String) = call("extras", mapOf("carries" to carries))

    fun stopGuidance() {
        if (trip.guiding) {
            stopping = true
            val t = trip.ended()
            trip = t
            routeGeoJson = EMPTY_GEOJSON
            routeBounds = null
            each { it.onTrip(t) }
            each { it.onRoute(EMPTY_GEOJSON, null) }
        }
        call("stop") { stopping = false }
    }

    /** A navigation request for the car session that is attached; false when there is none to take it. */
    fun navRequest(req: NavRequest): Boolean {
        if (!carConnected) return false
        each { it.onNavRequest(req) }
        return true
    }

    /** A voice search for the car session that is attached; false when there is none to take it. */
    fun searchRequest(search: GeoView.Search): Boolean {
        if (!carConnected) return false
        each { it.onSearchRequest(search) }
        return true
    }

    /** A custom action for the car session that is attached; false when there is none to take it. */
    fun carAction(action: CarAction): Boolean {
        if (!carConnected) return false
        each { it.onCarAction(action) }
        return true
    }

    /** For the tests: answers in place of Dart (a car session with no Flutter engine). */
    internal var dartForTests: ((method: String, args: Any?, done: (Any?) -> Unit) -> Unit)? = null

    /** Asks Dart; [done] gets the answer, or null when Dart is not there yet or failed. */
    fun call(method: String, args: Any? = null, done: (Any?) -> Unit = {}) {
        dartForTests?.let { fake ->
            main.post { fake(method, args, done) }
            return
        }
        val ch = channel
        if (ch == null || !dartReady) {
            main.post { done(null) }
            return
        }
        ch.invokeMethod(method, args, object : MethodChannel.Result {
            override fun success(result: Any?) = done(result)
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = done(null)
            override fun notImplemented() = done(null)
        })
    }

    /** Tells each listener; one that fails is logged and the others still hear (the reply to Dart is already sent). */
    private inline fun each(f: (Listener) -> Unit) {
        for (l in listeners.toList()) {
            try {
                f(l)
            } catch (e: Exception) {
                android.util.Log.w("CacheCar", "car listener failed", e)
            }
        }
    }

    /** For the tests: what Dart would push. */
    internal fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hello" -> {
                dartReady = true
                result.success(connectionState("connected"))
                each { it.onDartReady() }
            }
            "trip" -> {
                @Suppress("UNCHECKED_CAST")
                var t = CarTrip.from(call.arguments as? Map<String, Any?> ?: emptyMap())
                // Sent before the phone heard the stop: guidance is over on the car. The phone's own "not guiding" clears it.
                if (t.guiding && stopping) t = t.ended() else stopping = false
                trip = t
                result.success(null)
                each { it.onTrip(t) }
            }
            "route" -> {
                val geo = call.argument<String>("geojson") ?: EMPTY_GEOJSON
                val b = (call.argument<List<Number>>("bounds"))?.map { it.toDouble() }?.toDoubleArray()
                routeGeoJson = geo
                routeBounds = b
                result.success(null)
                each { it.onRoute(geo, b) }
            }
            "pins" -> {
                CarPins.receive(call.arguments as? Map<*, *> ?: emptyMap<String, Any?>())
                result.success(null)
                each { it.onPins() }
            }
            "savedChanged" -> {
                result.success(null)
                each { it.onSavedChanged() }
            }
            "styleChanged" -> {
                result.success(null)
                each { it.onStyleChanged() }
            }
            "notice" -> {
                result.success(null)
                val text = call.argument<String>("text") ?: ""
                if (text.isNotBlank()) each { it.onNotice(text) }
            }
            "prompt" -> {
                audio?.prompt(call.argument<String>("text") ?: "")
                result.success(null)
            }
            "promptStop", "promptDone" -> {
                // Stopped, or the phone's voice has said its prompts: the navigation focus is let go at once.
                audio?.release()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** For the tests. */
    internal fun reset() {
        listeners.clear()
        trip = CarTrip.EMPTY
        routeGeoJson = null
        routeBounds = null
        CarPins.clear()
        carConnected = false
        routeChoiceAlerts = false
        routeChoiceVisible = false
        stopping = false
        dartReady = false
        channel = null
        audio = null
        dartForTests = null
    }

    const val EMPTY_GEOJSON = "{\"type\":\"FeatureCollection\",\"features\":[]}"
}
