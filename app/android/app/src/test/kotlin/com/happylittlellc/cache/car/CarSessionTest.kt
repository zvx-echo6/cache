package com.happylittlellc.cache.car

import android.content.Intent
import android.net.Uri
import android.os.Looper
import android.os.IBinder
import androidx.car.app.AppManager
import androidx.car.app.CarContext
import androidx.car.app.HandshakeInfo
import androidx.car.app.HostDispatcher
import androidx.car.app.ICarHost
import androidx.car.app.OnDoneCallback
import androidx.car.app.SurfaceCallback
import androidx.car.app.navigation.INavigationHost
import androidx.car.app.navigation.NavigationManagerCallback
import androidx.car.app.serialization.Bundleable
import androidx.car.app.model.ListTemplate
import androidx.car.app.model.Alert
import androidx.car.app.model.MessageTemplate
import androidx.car.app.model.Row
import androidx.car.app.model.SearchTemplate
import androidx.car.app.model.Template
import androidx.car.app.navigation.model.MapWithContentTemplate
import androidx.car.app.navigation.model.MessageInfo
import androidx.car.app.navigation.model.NavigationTemplate
import androidx.car.app.navigation.model.RoutingInfo
import androidx.car.app.testing.SessionController
import androidx.car.app.testing.TestAppManager
import androidx.car.app.testing.TestCarContext
import androidx.car.app.testing.TestScreenManager
import androidx.car.app.testing.navigation.TestNavigationManager
import androidx.lifecycle.Lifecycle
import org.robolectric.RuntimeEnvironment
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** The car session and its screens against the Car App Library's test host: the templates build within the library's limits. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class CarSessionTest {
    private lateinit var car: TestCarContext

    private fun push(method: String, args: Any?) {
        CarLink.handle(MethodCall(method, args), object : MethodChannel.Result {
            override fun success(result: Any?) {}
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {}
            override fun notImplemented() {}
        })
    }

    private fun trip(phase: String, extra: Map<String, Any?> = emptyMap()): Map<String, Any?> = mapOf<String, Any?>(
        "phase" to phase, "available" to true, "units" to "imperial", "routing" to false, "voiceOn" to true,
        "destination" to mapOf("name" to "Cassia Regional Hospital", "address" to "1501 Hiland Ave", "lat" to 42.5, "lon" to -113.5),
        "routes" to listOf(mapOf("index" to 0, "distanceM" to 24000.0, "durationS" to 1200, "via" to "Via Road 0")),
        "routeIndex" to 0, "position" to mapOf("lat" to 42.5, "lon" to -113.77, "heading" to 90.0),
    ) + extra

    private val guiding = mapOf<String, Any?>(
        "step" to mapOf("turn" to "left", "type" to "left", "cue" to "Turn left onto Road 1.", "road" to "Road 1", "distanceM" to 400.0),
        "remainingM" to 21600.0, "remainingS" to 1080, "etaMs" to 1_794_200_000_000L, "currentRoad" to "Road 0",
    )

    private fun templateOf(screen: androidx.car.app.Screen): Template = screen.onGetTemplate()

    @Before
    fun setUp() {
        CarLink.reset()
        car = TestCarContext.createCarContext(RuntimeEnvironment.getApplication())
    }

    @After
    fun tearDown() = CarLink.reset()

    private fun start(intent: Intent = Intent(), session: CarSession = CarSession(startEngine = {})): SessionController {
        val c = SessionController(session, car, intent)
        // The test library drives the Session's public lifecycle only; the car context's own (which the ScreenManager follows,
        // as the host's does) is moved here too, so screens pushed later are created and started as on a real host.
        car.lifecycleOwner.registry.currentState = Lifecycle.State.CREATED
        c.moveToState(Lifecycle.State.CREATED)
        car.lifecycleOwner.registry.currentState = Lifecycle.State.RESUMED
        c.moveToState(Lifecycle.State.RESUMED)
        shadowOf(Looper.getMainLooper()).idle()
        return c
    }

    private val screens get() = car.getCarService(TestScreenManager::class.java)
    private val nav get() = car.getCarService(TestNavigationManager::class.java)

    private class AlertHost(car: TestCarContext) : AppManager(car, HostDispatcher(), car.lifecycleOwner.lifecycle) {
        val shown = mutableListOf<Alert>()
        val dismissed = mutableListOf<Int>()

        override fun setSurfaceCallback(surfaceCallback: SurfaceCallback?) {}
        override fun showAlert(alert: Alert) { shown += alert }
        override fun dismissAlert(alertId: Int) { dismissed += alertId }
    }

    private fun alertHost(apiLevel: Int): AlertHost {
        car.updateHandshakeInfo(HandshakeInfo("example.host", apiLevel))
        return AlertHost(car).also { car.overrideCarService(AppManager::class.java, it) }
    }

    private fun routeChoice(token: String) = mapOf(
        "token" to token, "revision" to 7L, "road" to "Bypass Road", "kind" to "closure", "reason" to "closure",
        "expiresAt" to System.currentTimeMillis() + 15_000, "deltaS" to 240, "alertTitle" to "Take Bypass Road",
        "alertSubtitle" to "Avoids the reported closure · 4 min longer", "acceptLabel" to "Take Bypass Road",
    )

    @Test
    fun alertIsDismissedByEndAndDisconnectWithoutAccepting() {
        val host = alertHost(7)
        val asked = mutableListOf<String>()
        CarLink.dartForTests = { method, _, done ->
            asked += method
            done(null)
        }
        val session = start()
        val withChoice = guiding + ("routeChoice" to routeChoice("first"))
        push("trip", trip("guiding", withChoice))
        assertTrue(host.shown.isEmpty())
        templateOf(screens.top)
        val main = shadowOf(Looper.getMainLooper())
        main.idle()
        val first = host.shown.single()
        assertTrue(CarLink.routeChoiceAlerts)
        (screens.top as NavigationScreen).stop()
        assertEquals(listOf(first.id), host.dismissed)

        main.idle()
        push("trip", trip("browsing"))
        push("trip", trip("guiding", guiding + ("routeChoice" to routeChoice("second"))))
        templateOf(screens.top)
        main.idle()
        assertEquals(2, host.shown.size)
        session.moveToState(Lifecycle.State.DESTROYED)
        for (alert in host.shown) alert.actions.single().onClickDelegate!!.sendClick(object : OnDoneCallback {})
        main.idle()
        assertEquals(host.shown.map { it.id }, host.dismissed)
        assertEquals(listOf("stop"), asked.filter { it != "routeChoiceVisibility" })
    }

    @Test
    fun aLiveOfferReturnsWhenTheGuidanceTemplateIsShownAgain() {
        val host = alertHost(7)
        val visibility = mutableListOf<Boolean>()
        CarLink.dartForTests = { method, args, done ->
            if (method == "routeChoiceVisibility") visibility += (args as Map<*, *>)["visible"] as Boolean
            done(null)
        }
        start()
        assertTrue(visibility.isEmpty())
        push("trip", trip("guiding", guiding + ("routeChoice" to routeChoice("first"))))
        val screen = screens.top as NavigationScreen
        val main = shadowOf(Looper.getMainLooper())
        templateOf(screen)
        main.idle()
        assertEquals(listOf(true), visibility)
        val first = host.shown.single()
        screen.openOverview()
        main.idle()
        assertEquals(listOf(true, false), visibility)
        assertEquals(listOf(first.id), host.dismissed)
        screens.pop()
        main.idle()
        assertEquals(listOf(true, false, true), visibility)
        assertEquals(listOf(first.id, first.id), host.shown.map { it.id })
    }

    @Test
    fun apiWithoutAlertsKeepsGuidanceAndOverviewOnly() {
        val host = alertHost(4)
        start()
        push("trip", trip("guiding", guiding + ("routeChoice" to routeChoice("first"))))
        val screen = screens.top as NavigationScreen
        val navigation = templateOf(screen) as NavigationTemplate
        assertEquals(4, navigation.actionStrip!!.actions.size)
        screen.openOverview()
        assertEquals(1, savedList(screens.top).singleList!!.items.size)
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(CarLink.routeChoiceAlerts)
        assertTrue(host.shown.isEmpty())
        assertTrue(host.dismissed.isEmpty())
    }

    @Test
    fun takingAnOfferSendsItsIdentityAndDeclinedResultsLeaveGuidanceRunning() {
        val host = alertHost(7)
        start()
        val main = shadowOf(Looper.getMainLooper())
        val hostReply = object : OnDoneCallback {}
        for (status in listOf("stale", "busy", "unavailable")) {
            val offer = routeChoice(status)
            val accepted = mutableListOf<Any?>()
            CarLink.dartForTests = { method, args, done ->
                if (method == "acceptRouteChoice") accepted += args
                done(mapOf("status" to status))
            }
            push("trip", trip("guiding", guiding + ("routeChoice" to offer)))
            templateOf(screens.top)
            main.idle()
            host.shown.last().actions.single().onClickDelegate!!.sendClick(hostReply)
            main.idle()
            assertEquals(listOf<Any?>(mapOf("token" to offer["token"], "revision" to offer["revision"])), accepted)
            assertTrue(screens.top is NavigationScreen)
            assertTrue(CarLink.trip.guiding)
            assertEquals(1, nav.navigationStartedCount)
            assertEquals(0, nav.navigationEndedCount)
        }
        assertEquals(3, host.shown.size)
        assertEquals(host.shown.map { it.id }, host.dismissed)
    }

    private fun place(n: Int, name: String = "Place $n"): Map<String, Any?> =
        mapOf("id" to "place:$n", "name" to name, "address" to "", "lat" to 42.0 + n, "lon" to -113.0, "distanceM" to 1000.0 * n)

    private fun savedList(screen: androidx.car.app.Screen): ListTemplate = (templateOf(screen) as MapWithContentTemplate).contentTemplate as ListTemplate

    private fun searchRows(screen: androidx.car.app.Screen): List<String> =
        (templateOf(screen) as SearchTemplate).itemList!!.items.map { (it as Row).title.toString() }

    @Test
    fun opensOnTheWholeMapWithSearchAndSavedPlacesButtons() {
        val asked = mutableListOf<String>()
        CarLink.dartForTests = { method, _, done ->
            asked += method
            done(null)
        }
        start()
        val home = screens.top
        assertTrue(home is HomeScreen)
        val t = templateOf(home) as NavigationTemplate
        // The map only: no guidance card.
        assertEquals(null, t.navigationInfo)
        // Search, then Saved places: icons with no words.
        val actions = t.actionStrip!!.actions
        assertEquals(2, actions.size)
        assertEquals(CarIcons.search, actions[0].icon)
        assertEquals(CarIcons.saved, actions[1].icon)
        for (a in actions) assertEquals(null, a.title)
        // The map buttons: pan, zoom in, zoom out.
        assertEquals(3, t.mapActionStrip!!.actions.size)
        assertEquals(androidx.car.app.model.Action.TYPE_PAN, t.mapActionStrip!!.actions[0].type)
        // Home does not ask the phone for saved places.
        assertFalse("saved" in asked)
        assertTrue(CarLink.carConnected)
        assertNotNull(nav.navigationManagerCallback)
    }

    @Test
    fun theHomeButtonsOpenSearchAndSavedPlaces() {
        CarLink.dartForTests = { _, _, done -> done(null) }
        start()
        val home = screens.top as HomeScreen
        home.openSaved()
        assertTrue(screens.top is SavedPlacesScreen)
        screens.pop()
        assertTrue(screens.top is HomeScreen)
        home.openSearch()
        assertTrue(screens.top is SearchScreen)
    }

    @Test
    fun theButtonsThatMustStayDoNotFadeOut() {
        val persistent = androidx.car.app.model.Action.FLAG_IS_PERSISTENT
        val primary = androidx.car.app.model.Action.FLAG_PRIMARY
        CarLink.dartForTests = { method, _, done -> done(if (method == "saved") (1..2).map { place(it) } else null) }
        start()
        // Home: Search and Saved places both stay on the map.
        val home = screens.top as HomeScreen
        val homeActions = (templateOf(home) as NavigationTemplate).actionStrip!!.actions
        assertEquals(2, homeActions.size)
        for (a in homeActions) assertEquals(persistent, a.flags and persistent)
        // Saved places: its Search button stays.
        home.openSaved()
        val saved = screens.top as SavedPlacesScreen
        shadowOf(Looper.getMainLooper()).idle()
        val savedActions = (templateOf(saved) as MapWithContentTemplate).actionStrip!!.actions
        assertEquals(1, savedActions.size)
        assertEquals(persistent, savedActions[0].flags and persistent)
        // Route preview: Start is the primary action and stays.
        val preview = RoutePreviewScreen(car, CarMapRenderer(car), CarPlace("place:1", "Cassia Regional Hospital", null, 42.5, -113.5, null))
        push("trip", trip("previewing"))
        val startAction = (templateOf(preview) as MapWithContentTemplate).actionStrip!!.actions[0]
        assertEquals("Start", startAction.title.toString())
        assertEquals(primary or persistent, startAction.flags and (primary or persistent))
    }

    @Test
    fun savedPlacesIsAListOverTheMapThatBackCloses() {
        CarLink.dartForTests = { method, _, done -> done(if (method == "saved") (1..8).map { place(it) } else null) }
        start()
        (screens.top as HomeScreen).openSaved()
        val saved = screens.top as SavedPlacesScreen
        // Asked for, not answered yet.
        assertTrue(savedList(saved).isLoading)
        shadowOf(Looper.getMainLooper()).idle()
        val t = templateOf(saved) as MapWithContentTemplate
        val list = t.contentTemplate as ListTemplate
        assertEquals("Saved places", list.header!!.title.toString())
        assertEquals(androidx.car.app.model.Action.TYPE_BACK, list.header!!.startHeaderAction!!.type)
        // No more rows than the screen's limit, in the phone's order.
        assertEquals(SavedPlacesScreen.MAX_ROWS, list.singleList!!.items.size)
        assertEquals("Place 1", (list.singleList!!.items[0] as Row).title.toString())
        // Search is its one button, and the map keeps its own.
        assertEquals(1, t.actionStrip!!.actions.size)
        assertEquals(CarIcons.search, t.actionStrip!!.actions[0].icon)
        assertNotNull(t.mapController!!.mapActionStrip)
    }

    @Test
    fun savedPlacesWithNoneSaysSo() {
        CarLink.dartForTests = { method, _, done -> done(if (method == "saved") emptyList<Any>() else null) }
        start()
        (screens.top as HomeScreen).openSaved()
        shadowOf(Looper.getMainLooper()).idle()
        val list = savedList(screens.top).singleList!!
        assertEquals(0, list.items.size)
        assertEquals("No saved places yet. Search for a place to go.", list.noItemsMessage.toString())
    }

    @Test
    fun theEmptySearchBoxListsSavedPlacesAndTypingReplacesThem() {
        CarLink.dartForTests = { method, _, done ->
            when (method) {
                "saved" -> done((1..8).map { place(it) })
                "search" -> done(listOf(place(20, "Found 20")))
                else -> done(null)
            }
        }
        start()
        (screens.top as HomeScreen).openSearch()
        val search = screens.top as SearchScreen
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals((1..SearchScreen.MAX_ROWS).map { "Place $it" }, searchRows(search))
        // The keyboard still opens with the empty box, as before.
        assertTrue((templateOf(search) as SearchTemplate).isShowKeyboardByDefault)
        // Typing: the places found take the list's place, after the usual wait.
        search.textChanged("found")
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(1))
        assertEquals(listOf("Found 20"), searchRows(search))
        // The box cleared: the saved places again.
        search.textChanged("")
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(1))
        assertEquals((1..SearchScreen.MAX_ROWS).map { "Place $it" }, searchRows(search))
    }

    @Test
    fun backFromARouteTheSearchBoxStillHoldsTheTextItsResultsAreFor() {
        val asked = mutableListOf<String>()
        CarLink.dartForTests = { method, args, done ->
            when (method) {
                "search" -> {
                    asked += (args as Map<*, *>)["query"] as String
                    done(listOf(place(20, "Found 20")))
                }
                else -> done(null)
            }
        }
        start()
        (screens.top as HomeScreen).openSearch()
        val search = screens.top as SearchScreen
        // Nothing typed: no text is put in the box.
        assertNull((templateOf(search) as SearchTemplate).initialSearchText)
        search.textChanged("found")
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(1))
        assertEquals(listOf("Found 20"), searchRows(search))
        // A route screen opened from a result, then Back: the template the host is given again has the results and, in the
        // box, the text they are for (it had the results over an empty box).
        screens.push(RoutePreviewScreen(car, CarMapRenderer(car), CarPlace("place:20", "Found 20", null, 62.0, -113.0, null)))
        screens.pop()
        assertTrue(screens.top === search)
        val back = templateOf(search) as SearchTemplate
        assertEquals("found", back.initialSearchText)
        assertEquals(listOf("Found 20"), searchRows(search))
        // The host reporting that same text again does not search again.
        search.textChanged("found")
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(1))
        assertEquals(listOf("found"), asked)
        // Submitted text is kept the same way, and new text still searches.
        search.submitted("other")
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("other", (templateOf(search) as SearchTemplate).initialSearchText)
        assertEquals(listOf("found", "other"), asked)
        // The box cleared: no text is put back.
        search.submitted("")
        assertNull((templateOf(search) as SearchTemplate).initialSearchText)
    }

    @Test
    fun aLateSavedAnswerDoesNotReplaceWhatWasFound() {
        CarLink.dartForTests = { method, _, done ->
            when (method) {
                "saved" -> android.os.Handler(Looper.getMainLooper()).postDelayed({ done(listOf(place(1), place(2))) }, 2000)
                "search" -> done(listOf(place(20, "Found 20")))
                else -> done(null)
            }
        }
        start()
        (screens.top as HomeScreen).openSearch()
        val search = screens.top as SearchScreen
        search.submitted("found")
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf("Found 20"), searchRows(search))
        // The saved places arrive now: the places found stay.
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(3))
        assertEquals(listOf("Found 20"), searchRows(search))
        // They are there once the box is cleared.
        search.submitted("")
        assertEquals(listOf("Place 1", "Place 2"), searchRows(search))
    }

    @Test
    fun theEmptySearchBoxWithNoSavedPlacesIsEmptyAsBefore() {
        CarLink.dartForTests = { method, _, done -> done(if (method == "saved") emptyList<Any>() else null) }
        start()
        (screens.top as HomeScreen).openSearch()
        shadowOf(Looper.getMainLooper()).idle()
        val items = (templateOf(screens.top) as SearchTemplate).itemList!!
        assertEquals(0, items.items.size)
        assertEquals(null, items.noItemsMessage)
    }

    @Test
    fun searchOpenedWithPlacesFoundDoesNotAskForSavedPlaces() {
        val asked = mutableListOf<String>()
        CarLink.dartForTests = { method, _, done ->
            asked += method
            done(null)
        }
        start()
        val search = SearchScreen(car, CarMapRenderer(car), "found", CarPlace.list(listOf(place(20, "Found 20"))))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf("Found 20"), searchRows(search))
        assertFalse("saved" in asked)
    }

    @Test
    fun guidanceStartedOnThePhoneShowsTurnByTurnAndTellsTheHost() {
        start()
        push("trip", trip("guiding", guiding))
        assertTrue(screens.top is NavigationScreen)
        assertEquals(1, nav.navigationStartedCount)
        assertEquals(1, nav.tripsSent.size)
        val t = templateOf(screens.top) as NavigationTemplate
        val info = t.navigationInfo as RoutingInfo
        assertEquals("Turn left onto Road 1.", info.currentStep!!.cue.toString())
        assertNotNull(t.destinationTravelEstimate)
        // End route, Route overview, the voice switch, Add stop.
        assertEquals(4, t.actionStrip!!.actions.size)
        assertEquals("End route", t.actionStrip!!.actions[0].title.toString())
        // The map buttons: pan, zoom in, zoom out (Recenter joins once the map was moved).
        assertEquals(3, t.mapActionStrip!!.actions.size)
        assertEquals(androidx.car.app.model.Action.TYPE_PAN, t.mapActionStrip!!.actions[0].type)
        // The host's own arrival time, remaining time and distance, in the phone's time zone.
        val est = t.destinationTravelEstimate!!
        assertEquals(1_794_200_000_000L, est.arrivalTimeAtDestination!!.timeSinceEpochMillis)
        assertEquals(java.util.TimeZone.getDefault().getOffset(1_794_200_000_000L) / 1000, est.arrivalTimeAtDestination!!.zoneOffsetSeconds)
        assertEquals(1080L, est.remainingTimeSeconds)
        assertEquals(13.0, est.remainingDistance!!.displayDistance, 0.0)
        // Guidance ends (Stop, arrival on the phone): the host is told and the car goes back to the map.
        push("trip", trip("browsing"))
        assertEquals(1, nav.navigationEndedCount)
        assertTrue(screens.top is HomeScreen)
    }

    @Test
    fun beforeTheFirstPositionTheTurnCardIsLoadingAndArrivalIsAMessage() {
        start()
        push("trip", trip("guiding"))
        val t = templateOf(screens.top) as NavigationTemplate
        assertTrue((t.navigationInfo as RoutingInfo).isLoading)
        push("trip", trip("guiding", guiding + mapOf("arrived" to true)))
        val a = templateOf(screens.top) as NavigationTemplate
        assertEquals("You have arrived", (a.navigationInfo as MessageInfo).title.toString())
    }

    @Test
    fun theHostStoppingNavigationStopsItAtOnce() {
        start()
        push("trip", trip("guiding", guiding))
        nav.navigationManagerCallback!!.onStopNavigation()
        // Stop went to Dart (not attached in this test); the host is told as soon as the trip says guidance ended.
        push("trip", trip("browsing"))
        assertEquals(1, nav.navigationEndedCount)
        assertFalse(screens.top is NavigationScreen)
    }

    // Bug: after another navigation source took over, the car kept the old turn strip and no route could be started.
    @Test
    fun theHostTakingNavigationAwayEndsGuidanceAtOnceAndANewRouteCanStart() {
        val asked = mutableListOf<String>()
        var answerStop: ((Any?) -> Unit)? = null
        CarLink.dartForTests = { method, _, done ->
            asked += method
            if (method == "stop") answerStop = done else done(null)
        }
        start()
        push("trip", trip("guiding", guiding))
        assertTrue(screens.top is NavigationScreen)
        // As the host does it: the library clears its own "navigating" flag, then calls the app's callback.
        nav.onStopNavigation()
        shadowOf(Looper.getMainLooper()).idle()
        // Over on the car before the phone has answered anything: the trip, the screen, the host.
        assertFalse(CarLink.trip.guiding)
        assertNull(CarLink.trip.step)
        assertNull(CarLink.trip.remainingS)
        assertEquals(CarLink.EMPTY_GEOJSON, CarLink.routeGeoJson)
        assertTrue(screens.top is HomeScreen)
        assertEquals(1, nav.navigationEndedCount)
        assertTrue("stop" in asked)
        // A trip the phone sent before it heard the stop does not start guidance again.
        push("trip", trip("guiding", guiding))
        assertFalse(CarLink.trip.guiding)
        assertEquals(1, nav.navigationStartedCount)
        assertTrue(screens.top is HomeScreen)
        // The phone has ended its guidance.
        push("trip", trip("browsing"))
        answerStop!!(null)
        // A new route, in the same car session: the preview has Start, and starting tells the host again.
        val screen = RoutePreviewScreen(car, CarMapRenderer(car), CarPlace("place:1", "Made Up Clinic", null, 42.5, -113.5, null))
        push("trip", trip("previewing"))
        assertEquals("Start", (templateOf(screen) as MapWithContentTemplate).actionStrip!!.actions[0].title.toString())
        push("trip", trip("guiding", guiding))
        assertTrue(CarLink.trip.guiding)
        assertEquals(2, nav.navigationStartedCount)
        assertTrue(screens.top is NavigationScreen)
    }

    // Car App Library 1.7.0: once the host has stopped navigation, the library's navigationEnded() sends nothing. If this
    // test's first half ever fails, the library changed and HostNavigation can go.
    @Test
    fun afterAHostStopNavigationEndedStillReachesTheHost() {
        var ended = 0
        val navHost = object : INavigationHost.Stub() {
            override fun navigationStarted() {}

            override fun navigationEnded() {
                ended++
            }

            override fun updateTrip(navState: Bundleable?) {}
        }
        val host = object : ICarHost.Stub() {
            override fun startCarApp(intent: Intent?) {}

            override fun getHost(type: String?): IBinder = navHost.asBinder()

            override fun finish() {}
        }
        val dispatcher = HostDispatcher()
        dispatcher.setCarHost(host)
        val m = TestNavigationManager(car, dispatcher)
        m.setNavigationManagerCallback(object : NavigationManagerCallback {})
        m.navigationStarted()
        m.onStopNavigation()
        m.navigationEnded()
        assertEquals(0, ended)
        assertTrue(HostNavigation.endAfterHostStop(m))
        assertEquals(1, ended)
    }

    @Test
    fun endRouteIsOverOnTheCarAtOnce() {
        val asked = mutableListOf<String>()
        CarLink.dartForTests = { method, _, _ -> asked += method }
        start()
        push("trip", trip("guiding", guiding))
        (screens.top as NavigationScreen).stop()
        // Before the phone answers (it never does in this test).
        assertFalse(CarLink.trip.guiding)
        assertTrue(screens.top is HomeScreen)
        assertEquals(1, nav.navigationEndedCount)
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue("stop" in asked)
    }

    // Bug: unplugging the car ended the route on the phone.
    @Test
    fun theCarGoingAwayInARealDriveLeavesThePhoneGuidingAndComingBackShowsGuidance() {
        val asked = mutableListOf<String>()
        CarLink.dartForTests = { method, _, done ->
            asked += method
            done(null)
        }
        var ended = 0
        val c = start(session = CarSession(startEngine = {}, endEngine = { ended++ }))
        push("trip", trip("guiding", guiding))
        // As the library does it when the session is destroyed: its own stop first (the app's callback is posted), then the
        // session's teardown, then the callback.
        nav.onStopNavigation()
        c.moveToState(Lifecycle.State.DESTROYED)
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse("stop" in asked)
        assertFalse(CarLink.carConnected)
        // The session says it has ended, once. The engine guidance runs in is never destroyed (SharedEngineTest).
        assertEquals(1, ended)
        // The car connects again; the phone, still guiding, pushes its trip.
        car = TestCarContext.createCarContext(RuntimeEnvironment.getApplication())
        start()
        assertTrue(screens.top is HomeScreen)
        push("trip", trip("guiding", guiding))
        assertTrue(screens.top is NavigationScreen)
        assertEquals(1, nav.navigationStartedCount)
        assertEquals(1, nav.tripsSent.size)
    }

    @Test
    fun aSessionSaysItHasEndedOnceWhateverWasOn() {
        val asked = mutableListOf<String>()
        CarLink.dartForTests = { method, _, done ->
            asked += method
            done(null)
        }
        var ended = 0
        // No guidance when the car leaves.
        start(session = CarSession(startEngine = {}, endEngine = { ended++ })).moveToState(Lifecycle.State.DESTROYED)
        assertEquals(1, ended)
        // A test drive (the host switched it on): the phone ends it when the car leaves (lib/car/car_bridge.dart), so the car
        // side does not ask for a stop here either.
        car = TestCarContext.createCarContext(RuntimeEnvironment.getApplication())
        val c = start(session = CarSession(startEngine = {}, endEngine = { ended++ }))
        nav.navigationManagerCallback!!.onAutoDriveEnabled()
        push("trip", trip("guiding", guiding))
        c.moveToState(Lifecycle.State.DESTROYED)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(2, ended)
        assertFalse("stop" in asked)
    }

    // Bug: a navigation request delivered to the phone's activity threw in Flutter and went nowhere.
    @Test
    fun aNavigationRequestThatReachedThePhoneGoesToTheCarSession() {
        val asked = mutableListOf<Pair<String, Any?>>()
        CarLink.dartForTests = { method, args, done ->
            asked += method to args
            done(null)
        }
        start()
        assertTrue(NavIntent.fromPhone(Intent(CarContext.ACTION_NAVIGATE, Uri.parse("geo:0,0?q=Made+Up+Clinic&intent=directions"))))
        shadowOf(Looper.getMainLooper()).idle()
        val a = asked.single { it.first == "navigateTo" }.second as Map<*, *>
        assertEquals("Made Up Clinic", a["query"])
        assertEquals(false, a["start"])
        assertEquals(false, a["stop"])
        assertNull(a["lat"])
    }

    // Voice search ("find gas near me": VIEW of geo:0,0?q=...): the car lists the places found, whatever the name, near the
    // position. The phone asks Dart for a search (no coordinates, so it is never taken for a place to go to).
    @Test
    fun aVoiceSearchThatReachedThePhoneListsThePlacesFoundOnTheCar() {
        val asked = mutableListOf<Pair<String, Any?>>()
        CarLink.dartForTests = { method, args, done ->
            asked += method to args
            done(if (method == "navigateTo") mapOf("places" to listOf(place(1), place(2))) else null)
        }
        start()
        assertTrue(NavIntent.fromPhone(Intent(Intent.ACTION_VIEW, Uri.parse("geo:43.6,-116.2?q=gas+station"))))
        shadowOf(Looper.getMainLooper()).idle()
        val a = asked.single { it.first == "navigateTo" }.second as Map<*, *>
        assertEquals("gas station", a["query"])
        assertEquals(true, a["search"])
        assertNull(a["lat"])
        assertEquals(false, a["stop"])
        assertEquals(listOf("Place 1", "Place 2"), searchRows(screens.top as SearchScreen))
    }

    // Coordinates with no search: the route is shown, not started (as intent=directions).
    @Test
    fun aGeoLinkWithOnlyCoordinatesShowsTheRouteOnTheCar() {
        val asked = mutableListOf<Pair<String, Any?>>()
        CarLink.dartForTests = { method, args, done ->
            asked += method to args
            done(null)
        }
        start()
        assertTrue(NavIntent.fromPhone(Intent(Intent.ACTION_VIEW, Uri.parse("geo:43.6,-116.2"))))
        shadowOf(Looper.getMainLooper()).idle()
        val a = asked.single { it.first == "navigateTo" }.second as Map<*, *>
        assertEquals(43.6, a["lat"])
        assertEquals(false, a["start"])
        assertEquals(false, a["search"])
    }

    // The car's own delivery (Android Auto hands the session the VIEW intent, at start or later).
    @Test
    fun aVoiceSearchFromAndroidAutoIsAskedOfThePhoneAtStartAndLater() {
        val asked = mutableListOf<Pair<String, Any?>>()
        CarLink.dartForTests = { method, args, done ->
            asked += method to args
            done(null)
        }
        val session = CarSession(startEngine = {})
        start(Intent(Intent.ACTION_VIEW, Uri.parse("geo:0,0?q=coffee")), session)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("coffee", (asked.single { it.first == "navigateTo" }.second as Map<*, *>)["query"])
        asked.clear()
        session.onNewIntent(Intent(Intent.ACTION_VIEW, Uri.parse("geo:0,0?q=pharmacy")))
        shadowOf(Looper.getMainLooper()).idle()
        val a = asked.single { it.first == "navigateTo" }.second as Map<*, *>
        assertEquals("pharmacy", a["query"])
        assertEquals(true, a["search"])
    }

    // Android Auto's own path: the request comes with the session's first screen, or to a session that is already up.
    @Test
    fun aNavigationRequestFromAndroidAutoIsAskedOfThePhoneAtStartAndLater() {
        val asked = mutableListOf<Pair<String, Any?>>()
        CarLink.dartForTests = { method, args, done ->
            asked += method to args
            done(null)
        }
        val session = CarSession(startEngine = {})
        start(Intent(CarContext.ACTION_NAVIGATE, Uri.parse("geo:42.5,-113.5")), session)
        shadowOf(Looper.getMainLooper()).idle()
        val first = asked.single { it.first == "navigateTo" }.second as Map<*, *>
        assertEquals(42.5, first["lat"])
        assertEquals(true, first["start"])
        assertEquals(false, first["stop"])
        asked.clear()
        session.onNewIntent(Intent(CarContext.ACTION_NAVIGATE, Uri.parse("geo:0,0?q=Made+Up+Clinic")))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("Made Up Clinic", (asked.single { it.first == "navigateTo" }.second as Map<*, *>)["query"])
    }

    // Bug: "add a stop" by voice during a drive ended the route and started a new one to the stop. The request says it is a
    // stop; a name the phone does not know as saved comes back as places for Add stop, listed over guidance, and the place
    // picked is added as the car's own Add stop adds it: guidance carries on, back on the same guidance screen.
    @Test
    fun anAddAStopRequestDuringADriveListsThePlacesForAddStopOverGuidance() {
        val asked = mutableListOf<Pair<String, Any?>>()
        CarLink.dartForTests = { method, args, done ->
            asked += method to args
            when (method) {
                "navigateTo" -> done(mapOf("places" to listOf(place(1), place(2)), "forStop" to true))
                "addStop" -> done(true)
                else -> done(null)
            }
        }
        val session = CarSession(startEngine = {})
        start(session = session)
        push("trip", trip("guiding", guiding))
        val guidance = screens.top as NavigationScreen
        session.onNewIntent(Intent(CarContext.ACTION_NAVIGATE, Uri.parse("geo:0,0?q=Place+1&intent=add_a_stop")))
        shadowOf(Looper.getMainLooper()).idle()
        val a = asked.single { it.first == "navigateTo" }.second as Map<*, *>
        assertEquals("Place 1", a["query"])
        assertEquals(true, a["stop"])
        assertEquals(true, a["start"])
        val search = screens.top as SearchScreen
        assertTrue(search.overGuidance)
        assertEquals(listOf("Place 1", "Place 2"), searchRows(search))
        // Trip updates while driving leave the list up.
        push("trip", trip("guiding", guiding))
        assertTrue(screens.top === search)
        search.open(CarPlace.list(listOf(place(2))).single())
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(mapOf("id" to "place:2"), asked.last { it.first == "addStop" }.second)
        assertTrue(screens.top === guidance)
        assertEquals(1, nav.navigationStartedCount)
    }

    // Coordinates, or a name the phone added as a stop at once: the phone answers that guidance carries on; the car stays on
    // guidance (no route preview, no list).
    @Test
    fun anAddAStopRequestThePhoneAddedLeavesTheGuidanceScreen() {
        val asked = mutableListOf<Pair<String, Any?>>()
        CarLink.dartForTests = { method, args, done ->
            asked += method to args
            if (method == "navigateTo") done(mapOf("started" to true, "id" to "pin:1", "added" to true)) else done(null)
        }
        val session = CarSession(startEngine = {})
        start(session = session)
        push("trip", trip("guiding", guiding))
        val guidance = screens.top as NavigationScreen
        session.onNewIntent(Intent(CarContext.ACTION_NAVIGATE, Uri.parse("geo:42.6,-113.6?q=Place+1&intent=add_a_stop")))
        shadowOf(Looper.getMainLooper()).idle()
        val a = asked.single { it.first == "navigateTo" }.second as Map<*, *>
        assertEquals(42.6, a["lat"])
        assertEquals(true, a["stop"])
        assertTrue(screens.top === guidance)
    }

    // Bug: place rows showed the distance and never the address.
    @Test
    fun aPlaceRowShowsTheDistanceAndTheAddress() {
        val row = placeRow(CarPlace("place:1", "Made Up Clinic", "12 Nowhere Lane", 42.5, -113.5, 2400.0), imperial = true) {}
        val text = row.texts[0].toCharSequence() as android.text.Spanned
        assertEquals("  · 12 Nowhere Lane", text.toString())
        val spans = text.getSpans(0, text.length, androidx.car.app.model.DistanceSpan::class.java)
        assertEquals(1, spans.size)
        // The distance takes the place of the first character only; the address after it is text.
        assertEquals(0, text.getSpanStart(spans[0]))
        assertEquals(1, text.getSpanEnd(spans[0]))
    }

    @Test
    fun theRoutePreviewListsRoutesWithStartOrSaysWhyNot() {
        start()
        val place = CarPlace("place:1", "Cassia Regional Hospital", null, 42.5, -113.5, null)
        val screen = RoutePreviewScreen(car, CarMapRenderer(car), place)
        push("trip", trip("previewing", mapOf("routing" to true, "routes" to emptyList<Any>())))
        assertTrue(((templateOf(screen) as MapWithContentTemplate).contentTemplate as ListTemplate).isLoading)
        push("trip", trip("previewing"))
        val ready = templateOf(screen) as MapWithContentTemplate
        val list = ready.contentTemplate as ListTemplate
        assertEquals(1, list.singleList!!.items.size)
        assertEquals("Start", ready.actionStrip!!.actions[0].title.toString())
        push("trip", trip("previewing", mapOf("routes" to emptyList<Any>(), "error" to "Waiting for your position")))
        val err = templateOf(screen) as MapWithContentTemplate
        assertEquals("Waiting for your position", (err.contentTemplate as MessageTemplate).message.toString())
    }

    @Test
    fun aNavigationIntentIsReadWhenTheCarOpensCache() {
        val intent = Intent(CarContext.ACTION_NAVIGATE, Uri.parse("geo:0,0?q=Home"))
        start(intent)
        assertTrue(screens.top is HomeScreen)
    }

    @Test
    fun theCarGoingAwayEndsNavigationWithTheHost() {
        val c = start()
        push("trip", trip("guiding", guiding))
        c.moveToState(Lifecycle.State.DESTROYED)
        assertEquals(1, nav.navigationEndedCount)
        assertFalse(CarLink.carConnected)
    }

    @Test
    fun theCarStartsCacheWithNoPhoneActivitySavedPlacesComeFromDartAndThePositionServiceRuns() {
        // No Flutter engine and no MainActivity: Dart answers through the test seam, after a moment as a cold start would.
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(android.Manifest.permission.ACCESS_FINE_LOCATION)
        val asked = mutableListOf<String>()
        CarLink.dartForTests = { method, _, done ->
            asked += method
            if (method == "saved") {
                android.os.Handler(Looper.getMainLooper()).postDelayed({
                    done(listOf(place(1)))
                }, 2000)
            } else {
                done(null)
            }
        }
        val c = start()
        (screens.top as HomeScreen).openSaved()
        val saved = screens.top as SavedPlacesScreen
        assertTrue(savedList(saved).isLoading)
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(3))
        assertEquals(1, savedList(saved).singleList!!.items.size)
        assertEquals(1, asked.count { it == "saved" })
        // Dart says the saved places changed (or the core opened after the first ask): the list is asked for again.
        push("savedChanged", null)
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(3))
        assertEquals(2, asked.count { it == "saved" })
        val started = shadowOf(app).nextStartedService
        assertEquals(CarLocationService::class.java.name, started.component!!.className)
        c.moveToState(Lifecycle.State.DESTROYED)
        assertEquals(CarLocationService::class.java.name, shadowOf(app).nextStoppedService.component!!.className)
    }

    @Test
    fun withoutLocationPermissionNoPositionServiceStarts() {
        CarLink.dartForTests = { _, _, done -> done(null) }
        start()
        assertEquals(null, shadowOf(RuntimeEnvironment.getApplication()).nextStartedService)
    }

    @Test
    fun aListenerThatFailsDoesNotStopTheOthers() {
        var heard = 0
        CarLink.addListener(object : CarLink.Listener {
            override fun onTrip(trip: CarTrip) = throw IllegalArgumentException("latitude must be between -90 and 90")
        })
        CarLink.addListener(object : CarLink.Listener {
            override fun onTrip(trip: CarTrip) {
                heard++
            }
        })
        push("trip", trip("browsing"))
        assertEquals(1, heard)
    }

    @Test
    fun dartHelloAnswersWhetherACarIsConnected() {
        var answer: Any? = null
        CarLink.handle(MethodCall("hello", null), object : MethodChannel.Result {
            override fun success(result: Any?) { answer = result }
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {}
            override fun notImplemented() {}
        })
        assertEquals(mapOf("connected" to false), answer)
        assertTrue(CarLink.dartReady)
    }

    @Test
    fun audioFocusIsHeldAboutAsLongAsThePrompt() {
        assertEquals(1500L + 80L * 10, CarAudio.holdMs("Turn left."))
        assertEquals(20_000L, CarAudio.holdMs("x".repeat(1000)))
        assertEquals(android.media.AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE, CarAudio.ATTRIBUTES.usage)
    }

    @Test
    fun thePhonesVoiceFinishingLetsTheNavigationFocusGoAtOnce() {
        val audio = CarAudio(RuntimeEnvironment.getApplication())
        CarLink.audio = audio
        try {
            push("prompt", mapOf("text" to "Turn left."))
            assertTrue(audio.held)
            var answered = false
            var unknown = false
            CarLink.handle(MethodCall("promptDone", null), object : MethodChannel.Result {
                override fun success(result: Any?) { answered = true }
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {}
                override fun notImplemented() { unknown = true }
            })
            assertTrue(answered)
            assertFalse(unknown)
            assertFalse(audio.held)
        } finally {
            CarLink.audio = null
        }
    }

    @Test
    fun anyLossOfAudioFocusMakesTheNextPromptAskForItAgain() {
        assertTrue(CarAudio.heldAfter(android.media.AudioManager.AUDIOFOCUS_GAIN))
        assertFalse(CarAudio.heldAfter(android.media.AudioManager.AUDIOFOCUS_LOSS))
        assertFalse(CarAudio.heldAfter(android.media.AudioManager.AUDIOFOCUS_LOSS_TRANSIENT))
        assertFalse(CarAudio.heldAfter(android.media.AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK))
    }

    @Test
    fun theGuidanceCardTakesTheThemesColorAndShowsTheNextStep() {
        start()
        // The trip's palette is the phone's chosen theme (here Tactical): its card color by day and by night alike.
        val pal = mapOf("theme" to "tactical", "route" to "#ff5a4a", "routeDriven" to "#7a2a24", "badge" to "#ff8a7d", "badgeGlyph" to "#3a0b07", "badgeEdge" to "#000000", "startDot" to "#8e2b24", "destDot" to "#ff5a4a", "posFill" to "#ff9a90", "posRing" to "#ff5a4a", "card" to "#120404", "cardText" to "#e0473c", "cardSecondary" to "#8e2b24", "hatch" to "#e0473c", "miniBg" to "#000000", "miniBorder" to "#4a1612", "hostCard" to "#3a0b07")
        val then = mapOf("turn" to "right", "type" to "right", "cue" to "Turn right onto Road 2.", "road" to "Road 2", "distanceM" to 8000.0)
        push("trip", trip("guiding", guiding + mapOf("palette" to pal, "then" to then)))
        val t = templateOf(screens.top) as NavigationTemplate
        assertEquals(0xFF3A0B07.toInt(), t.backgroundColor!!.colorDark)
        assertEquals(0xFF3A0B07.toInt(), t.backgroundColor!!.color)
        assertEquals("Turn right onto Road 2.", (t.navigationInfo as RoutingInfo).nextStep!!.cue.toString())
    }

    @Test
    fun theCarsBackKeyDuringGuidanceLeavesTheGuidanceScreenUp() {
        start()
        push("trip", trip("guiding", guiding))
        val guidance = screens.top as NavigationScreen
        // Back on the guidance screen: the same screen stays (it was popped, and the home screen with Search and Saved places
        // showed until the next trip update pushed a new guidance screen).
        car.onBackPressedDispatcher.onBackPressed()
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(screens.top === guidance)
        assertTrue(templateOf(screens.top) is NavigationTemplate)
        assertNotNull((templateOf(screens.top) as NavigationTemplate).navigationInfo)
        // Again, and after a trip update: still the one screen, never a new one.
        car.onBackPressedDispatcher.onBackPressed()
        push("trip", trip("guiding", guiding))
        assertTrue(screens.top === guidance)
        // On the route overview Back still closes the overview and guidance is under it.
        guidance.openOverview()
        assertTrue(screens.top is RouteOverviewScreen)
        car.onBackPressedDispatcher.onBackPressed()
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(screens.top === guidance)
        // End route still leaves guidance.
        push("trip", trip("browsing"))
        assertTrue(screens.top is HomeScreen)
    }

    @Test
    fun addStopBesideStartPicksAPlaceAndComesBackToTheRouteWithTheStopNamed() {
        val asked = mutableListOf<Pair<String, Any?>>()
        var answer = true
        CarLink.dartForTests = { method, args, done ->
            asked += method to args
            when (method) {
                "saved" -> done(listOf(place(1), place(2)))
                "addStop" -> done(answer)
                else -> done(null)
            }
        }
        start()
        val route = RoutePreviewScreen(car, CarMapRenderer(car), CarPlace("place:9", "Cassia Regional Hospital", null, 42.5, -113.5, null))
        screens.push(route)
        push("trip", trip("previewing"))
        // Start, and Add stop beside it (the phone's own words).
        val strip = (templateOf(route) as MapWithContentTemplate).actionStrip!!.actions
        assertEquals(2, strip.size)
        assertEquals("Start", strip[0].title.toString())
        assertEquals("Add stop", strip[1].title.toString())
        // It opens the saved places, titled Add stop.
        route.addStop()
        val saved = screens.top as SavedPlacesScreen
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("Add stop", savedList(saved).header!!.title.toString())
        // Before Start this screen's Search button shows, so the list is the saved places only (no search row).
        assertEquals(listOf("Place 1", "Place 2"), savedList(saved).singleList!!.items.map { (it as Row).title.toString() })
        // The phone says no (it gives the reason in a notice): the list stays for another choice.
        answer = false
        saved.open(CarPlace.list(listOf(place(1))).single())
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(screens.top === saved)
        // A place picked: the phone is asked to add that place as a stop, and the route screen is back. No new route screen.
        answer = true
        saved.open(CarPlace.list(listOf(place(2))).single())
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(mapOf("id" to "place:2"), asked.last { it.first == "addStop" }.second)
        assertTrue(screens.top === route)
        assertEquals(1, asked.count { it.first == "directions" })
        // The phone's new route comes with its stops: the route's row names them as the phone's route panel does.
        val stops = listOf(mapOf("name" to "Place 2", "address" to ""), mapOf("name" to "Place 1", "address" to "9 Road 3"))
        push("trip", trip("previewing", mapOf("stops" to stops)))
        assertEquals(2, CarLink.trip.stops.size)
        assertNull(CarLink.trip.stops[0].address)
        assertEquals("9 Road 3", CarLink.trip.stops[1].address)
        // The route's row, then a row for each stop: both names can be read (one line under the route was cut after the first).
        val rows = ((templateOf(route) as MapWithContentTemplate).contentTemplate as ListTemplate).singleList!!.items.map { it as Row }
        assertEquals(3, rows.size)
        assertEquals("Via Road 0", rows[0].texts[0].toString())
        assertEquals(listOf("Stop 1: Place 2", "Stop 2: Place 1"), rows.drop(1).map { it.title.toString() })
        assertEquals(0, rows[1].texts.size)
        assertEquals("9 Road 3", rows[2].texts[0].toString())
        // Start and Add stop are still there.
        assertEquals(listOf("Start", "Add stop"), (templateOf(route) as MapWithContentTemplate).actionStrip!!.actions.map { it.title.toString() })
        // Its Search button searches for a stop too.
        route.addStop()
        (screens.top as SavedPlacesScreen).search()
        val search = screens.top as SearchScreen
        search.open(CarPlace.list(listOf(place(3))).single())
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(mapOf("id" to "place:3"), asked.last { it.first == "addStop" }.second)
        assertTrue(screens.top === route)
    }

    @Test
    fun addStopDuringGuidanceStaysUpOverGuidanceAndGoesBackToIt() {
        val asked = mutableListOf<Pair<String, Any?>>()
        CarLink.dartForTests = { method, args, done ->
            asked += method to args
            when (method) {
                "saved" -> done(listOf(place(1), place(2)))
                "addStop" -> done(true)
                else -> done(null)
            }
        }
        start()
        push("trip", trip("guiding", guiding))
        val guidance = screens.top as NavigationScreen
        // The fourth action of the strip, with the place-and-plus icon.
        val strip = (templateOf(guidance) as NavigationTemplate).actionStrip!!.actions
        assertEquals(4, strip.size)
        assertEquals(CarIcons.addStop, strip[3].icon)
        guidance.addStop()
        val saved = screens.top as SavedPlacesScreen
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("Add stop", savedList(saved).header!!.title.toString())
        // During a drive the host's turn strip covers this screen's Search button: the first row opens the search, in the
        // search box's own words, and the saved places follow.
        val picks = savedList(saved).singleList!!.items.map { it as Row }
        assertEquals(listOf("Search for a place", "Place 1", "Place 2"), picks.map { it.title.toString() })
        assertNotNull(picks[0].onClickDelegate)
        // Trip updates come every second while driving: the list stays up (it was thrown away for a new guidance screen).
        push("trip", trip("guiding", guiding))
        assertTrue(screens.top === saved)
        saved.search()
        val search = screens.top as SearchScreen
        push("trip", trip("guiding", guiding))
        assertTrue(screens.top === search)
        // A place picked: asked of the phone, and the same guidance screen is back; the host was told of one navigation only.
        search.open(CarPlace.list(listOf(place(2))).single())
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(mapOf("id" to "place:2"), asked.last { it.first == "addStop" }.second)
        assertTrue(screens.top === guidance)
        assertEquals(1, nav.navigationStartedCount)
        // The route overview lists the stops still ahead, in order, then the destination.
        val stops = listOf(mapOf("number" to 1, "name" to "Place 2", "address" to "12 Road 4"), mapOf("number" to 2, "name" to "Place 1", "address" to ""))
        push("trip", trip("guiding", guiding + mapOf("stops" to stops)))
        guidance.openOverview()
        val rows = ((templateOf(screens.top) as MapWithContentTemplate).contentTemplate as ListTemplate).singleList!!.items.map { it as Row }
        assertEquals(listOf("Stop 1: Place 2", "Stop 2: Place 1", "Cassia Regional Hospital"), rows.map { it.title.toString() })
        // The first stop is passed: the one that is left keeps its number, the one the turn card says ("Stop 2 reached"). It
        // was listed as Stop 1.
        push("trip", trip("guiding", guiding + mapOf("stops" to stops.drop(1))))
        val left = ((templateOf(screens.top) as MapWithContentTemplate).contentTemplate as ListTemplate).singleList!!.items.map { it as Row }
        assertEquals(listOf("Stop 2: Place 1", "Cassia Regional Hospital"), left.map { it.title.toString() })
        push("trip", trip("guiding", guiding + mapOf("stops" to stops)))
        assertEquals("12 Road 4", rows[0].texts[0].toString())
        screens.pop()
        assertTrue(screens.top === guidance)
        // Arrived: nothing to add a stop to.
        push("trip", trip("guiding", guiding + mapOf("arrived" to true)))
        assertEquals(3, (templateOf(guidance) as NavigationTemplate).actionStrip!!.actions.size)
        // Guidance ends while the list is up: it goes with the guidance screen.
        push("trip", trip("guiding", guiding))
        guidance.addStop()
        push("trip", trip("browsing"))
        assertTrue(screens.top is HomeScreen)
    }

    @Test
    fun routeOverviewShowsTheWholeRouteAndBackReturnsToGuidance() {
        start()
        val two = listOf(
            mapOf("index" to 0, "distanceM" to 24000.0, "durationS" to 1200, "via" to "Via Road 0"),
            mapOf("index" to 1, "distanceM" to 26000.0, "durationS" to 1300, "via" to "Via Road 9"),
        )
        push("trip", trip("guiding", guiding + mapOf("routes" to two)))
        val nav = screens.top as NavigationScreen
        // The overview button is the second one in the action strip.
        assertEquals(4, (templateOf(nav) as NavigationTemplate).actionStrip!!.actions.size)
        nav.openOverview()
        assertTrue(screens.top is RouteOverviewScreen)
        val t = templateOf(screens.top) as MapWithContentTemplate
        val list = (t.contentTemplate as ListTemplate)
        assertEquals(3, list.singleList!!.items.size)
        assertEquals(androidx.car.app.model.Action.TYPE_BACK, list.header!!.startHeaderAction!!.type)
        // A trip update while the overview is up does not throw it away.
        push("trip", trip("guiding", guiding + mapOf("routes" to two)))
        assertTrue(screens.top is RouteOverviewScreen)
        // Guidance ending takes the car back to the map.
        push("trip", trip("browsing"))
        assertTrue(screens.top is HomeScreen)
    }

    // Link audit: the "Stop N" rows of the route choice and of the route overview show that stop on the car's map.
    @Test
    fun routeChoiceStopRowsShowTheirStopOnTheMap() {
        start()
        val stops = listOf(
            mapOf("number" to 1, "name" to "Place 2", "address" to "", "lat" to 10.5, "lon" to 20.25),
            mapOf("number" to 2, "name" to "Place 1", "address" to "", "lat" to 10.75, "lon" to 20.5),
        )
        // The route choice with its stops.
        val map = CarMapRenderer(car)
        val route = RoutePreviewScreen(car, map, CarPlace("place:9", "Made Up Clinic", null, 11.0, 21.0, null))
        screens.push(route)
        push("trip", trip("previewing", mapOf("stops" to stops)))
        assertEquals(10.5, CarLink.trip.stops[0].lat!!, 1e-9)
        assertEquals(20.5, CarLink.trip.stops[1].lon!!, 1e-9)
        val rows = ((templateOf(route) as MapWithContentTemplate).contentTemplate as ListTemplate).singleList!!.items.map { it as Row }
        assertEquals(listOf("Stop 1: Place 2", "Stop 2: Place 1"), rows.drop(1).map { it.title.toString() })
        assertNull(rows[0].onClickDelegate)
        assertNotNull(rows[1].onClickDelegate)
        assertNotNull(rows[2].onClickDelegate)
        route.showStop(CarLink.trip.stops[1])
        assertEquals(listOf(10.75, 20.5), map.shownPoint!!.toList())
    }

    @Test
    fun routeOverviewStopRowsShowTheirStopOnTheMap() {
        start()
        val stops = listOf(
            mapOf("number" to 1, "name" to "Place 2", "address" to "", "lat" to 10.5, "lon" to 20.25),
            mapOf("number" to 2, "name" to "Place 1", "address" to "", "lat" to 10.75, "lon" to 20.5),
        )
        push("trip", trip("guiding", guiding + mapOf("stops" to stops)))
        val guidance = screens.top as NavigationScreen
        guidance.openOverview()
        val overview = screens.top as RouteOverviewScreen
        val listed = ((templateOf(overview) as MapWithContentTemplate).contentTemplate as ListTemplate).singleList!!.items.map { it as Row }
        assertEquals(listOf("Stop 1: Place 2", "Stop 2: Place 1"), listed.take(2).map { it.title.toString() })
        assertNotNull(listed[0].onClickDelegate)
        assertNotNull(listed[1].onClickDelegate)
        overview.showStop(CarLink.trip.stops[0])
        assertEquals(listOf(10.5, 20.25), overview.mapRenderer.shownPoint!!.toList())
        // A phone that sends no position for a stop: its row is not tappable.
        push("trip", trip("guiding", guiding + mapOf("stops" to listOf(mapOf("number" to 1, "name" to "Place 3", "address" to "")))))
        val bare = ((templateOf(overview) as MapWithContentTemplate).contentTemplate as ListTemplate).singleList!!.items.map { it as Row }
        assertNull(bare[0].onClickDelegate)
    }

    @Test
    fun routeOverviewDestinationRowShowsTheDestinationOnTheMap() {
        start()
        push("trip", trip("guiding", guiding + mapOf("destination" to mapOf("name" to "Made Up Clinic", "address" to "", "lat" to 11.5, "lon" to 21.5))))
        val guidance = screens.top as NavigationScreen
        guidance.openOverview()
        val overview = screens.top as RouteOverviewScreen
        val rows = ((templateOf(overview) as MapWithContentTemplate).contentTemplate as ListTemplate).singleList!!.items.map { it as Row }
        val dest = rows.first { it.title.toString() == "Made Up Clinic" }
        assertNotNull(dest.onClickDelegate)
        overview.showDestination()
        assertEquals(listOf(11.5, 21.5), overview.mapRenderer.shownPoint!!.toList())
    }

    // Custom actions from the assistant (geo.action:?act=...), both ways in: the session's first intent and a later one.
    private fun action(code: String) = Intent(Intent.ACTION_VIEW, Uri.parse("geo.action:?act=$code"))

    private fun askedOfDart(): MutableList<Pair<String, Any?>> {
        val asked = mutableListOf<Pair<String, Any?>>()
        CarLink.dartForTests = { method, args, done ->
            asked += method to args
            done(null)
        }
        return asked
    }

    @Test
    fun exitNavigationEndsTheRouteAsTheEndRouteButtonDoes() {
        val asked = askedOfDart()
        val session = CarSession(startEngine = {})
        start(session = session)
        push("trip", trip("guiding", guiding))
        session.onNewIntent(action("exit_navigation"))
        assertFalse(CarLink.trip.guiding)
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue("stop" in asked.map { it.first })
    }

    @Test
    fun muteAndUnmuteAskThePhoneForTheVoiceSwitch() {
        val asked = askedOfDart()
        val session = CarSession(startEngine = {})
        start(session = session)
        session.onNewIntent(action("mute"))
        session.onNewIntent(action("unmute"))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf<Any?>(mapOf("on" to false), mapOf("on" to true)), asked.filter { it.first == "voice" }.map { it.second })
    }

    @Test
    fun theQuestionsAboutTheTripAreAskedOfThePhoneToSay() {
        val asked = askedOfDart()
        val session = CarSession(startEngine = {})
        start(session = session)
        for (code in listOf("eta", "time_to_destination", "distance_to_destination", "query_next_turn", "distance_to_next_turn", "time_to_next_turn", "query_destination")) {
            session.onNewIntent(action(code))
        }
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(
            listOf("eta", "eta", "distance", "turn", "turn", "turn", "destination"),
            asked.filter { it.first == "answer" }.map { (it.second as Map<*, *>)["kind"] },
        )
    }

    @Test
    fun routeOverviewOpensTheOverviewScreenWhileGuiding() {
        askedOfDart()
        val session = CarSession(startEngine = {})
        start(session = session)
        push("trip", trip("guiding", guiding))
        assertTrue(screens.top is NavigationScreen)
        session.onNewIntent(action("route_overview"))
        assertTrue(screens.top is RouteOverviewScreen)
        // Asked again with it up: no second overview.
        val depth = screens.screenStack.size
        session.onNewIntent(action("route_overview"))
        assertEquals(depth, screens.screenStack.size)
    }

    @Test
    fun routeOverviewWithNoRouteLeavesItToThePhoneToSayNoRouteIsRunning() {
        val asked = askedOfDart()
        val session = CarSession(startEngine = {})
        start(session = session)
        session.onNewIntent(action("route_overview"))
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(screens.top is HomeScreen)
        assertEquals("route", (asked.single { it.first == "answer" }.second as Map<*, *>)["kind"])
    }

    @Test
    fun anUnsupportedActionGetsOneToastAndNothingElse() {
        val asked = askedOfDart()
        val session = CarSession(startEngine = {})
        start(session = session)
        asked.clear()
        session.onNewIntent(action("follow_mode"))
        session.onNewIntent(Intent(Intent.ACTION_VIEW, Uri.parse("geo.action:?other=1")))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf<CharSequence>("Cache can't do that yet.", "Cache can't do that yet."), car.getCarService(TestAppManager::class.java).toastsShown)
        assertTrue(asked.isEmpty())
    }

    @Test
    fun anActionThatOpensTheCarIsHandledOnceTheFirstScreenIsUp() {
        val asked = askedOfDart()
        start(action("mute"))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(mapOf("on" to false), asked.single { it.first == "voice" }.second)
    }
}
