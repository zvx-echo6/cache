package com.happylittlellc.cache

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.KeyguardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.content.Context
import android.net.Uri
import android.net.wifi.WifiManager
import android.provider.OpenableColumns
import java.io.File
import android.os.Bundle
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import android.os.Build
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import com.happylittlellc.cache.car.GeoView
import com.happylittlellc.cache.car.NavIntent
import com.happylittlellc.cache.car.SharedEngine
import com.happylittlellc.cache.connection.ConnectionKeepService
import com.happylittlellc.cache.connection.MulticastHold
import com.happylittlellc.cache.groups.GroupLocationRestore
import com.happylittlellc.cache.location.SharedLocationService
import com.happylittlellc.cache.fgs.FgsAddArm
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var systemUiChannel: MethodChannel? = null
    private var systemBarsConfigured = false
    private var hideStatusBar = false
    private var keyboardVisible = false
    private val restoreSystemBars = Runnable { applySystemBars() }

    // Test APK only (BuildConfig.TEST_APK): the bench's launch extra, read by Dart through the cache/bench channel. In the release
    // build nothing is read and the channel answers zeros.
    private var benchPrereadMbps: Int? = null  // null: the extra was not given (the app's default applies)
    private var benchDateOffsetDays: Int? = null  // cache_date_offset_days: shifts the system prompt's date line only
    private var benchEmbedThreads: Int? = null  // cache_embed_threads: the search model's thread count (measurement)
    private var benchUbatch: Int? = null  // cache_ubatch: the chat context's n_ubatch (measurement)

    // LiteRT build only (BuildConfig.CACHE_LITERT, which needs the test APK): the intent extra cache_litert_backend (cpu or gpu) is
    // the last explicit backend choice. It is kept in SharedPreferences (the file and key LiteRtBridge reads at load; default cpu)
    // and answered through the cache/bench map. Any other value is ignored.
    private fun liteRtBackend(): String =
        getSharedPreferences("cache_litert", Context.MODE_PRIVATE).getString("backend", "cpu") ?: "cpu"

    private fun readLiteRtBackend(i: Intent) {
        if (!BuildConfig.CACHE_LITERT || !i.hasExtra("cache_litert_backend")) return
        val b = i.getStringExtra("cache_litert_backend")
        if (b != "cpu" && b != "gpu") return
        getSharedPreferences("cache_litert", Context.MODE_PRIVATE).edit().putString("backend", b).apply()
    }

    // The LiteRT-LM test engine (src/litert, merged only with -PcacheLiteRt=true): found by name so this source set compiles
    // without it. In any other build the class is absent and this does nothing.
    private fun liteRtRegister(flutterEngine: FlutterEngine) {
        try {
            Class.forName("com.happylittlellc.cache.litert.LiteRtBridge")
                .getMethod("register", Context::class.java, io.flutter.plugin.common.BinaryMessenger::class.java)
                .invoke(null, this, flutterEngine.dartExecutor.binaryMessenger)
        } catch (_: ClassNotFoundException) {
        }
    }

    private fun readBenchExtras(i: Intent?) {
        if (!BuildConfig.TEST_APK || i == null) return
        readLiteRtBackend(i)
        if (i.hasExtra("cache_preread_mbps")) benchPrereadMbps = i.getIntExtra("cache_preread_mbps", 0)
        if (i.hasExtra("cache_date_offset_days")) benchDateOffsetDays = i.getIntExtra("cache_date_offset_days", 0)
        if (i.hasExtra("cache_embed_threads")) benchEmbedThreads = i.getIntExtra("cache_embed_threads", 0)
        if (i.hasExtra("cache_ubatch")) benchUbatch = i.getIntExtra("cache_ubatch", 0)
    }

    // A cachelink: link or a cached.info group invite. Held until Dart takes it (a cold start: the link arrives before
    // Dart listens) and also pushed to a running Dart on the co.cache/link channel. Flutter's own deep-link routing is off
    // (flutter_deeplinking_enabled in the manifest), so the link never becomes a route.
    private var linkChannel: MethodChannel? = null
    private var pendingLink: String? = null

    private fun readLink(i: Intent?) {
        if (i == null || i.action != Intent.ACTION_VIEW) return
        // An activity brought back from the Recents list repeats the intent it was first started with; that is not a new link.
        if ((i.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return
        val uri = i.data ?: return
        val link = i.dataString ?: return
        // An explicit intent can bypass the manifest. Match the raw target, and leave full payload validation to Dart.
        if (!"cachelink".equals(uri.scheme, ignoreCase = true) && !link.startsWith("https://cached.info/join#")) return
        // Cleared so a re-created activity does not deliver the same link again.
        i.data = null
        pendingLink = link
        linkChannel?.invokeMethod("opened", link, object : MethodChannel.Result {
            override fun success(result: Any?) { if (pendingLink == link) pendingLink = null }
            override fun error(code: String, message: String?, details: Any?) {}
            override fun notImplemented() {}
        })
    }

    // A GPX, KML or Markdown file another app opened with Cache ("Open in Cache": an ACTION_VIEW with a content: or file: data URI).
    // The bytes are read here (a content: URI needs no storage permission) into a copy in the app's cache folder, and Dart gets the
    // name and the copy's path on the co.cache/file channel: held until Dart takes them (a cold start) and also pushed to a running
    // Dart. A file that cannot be read goes on with an empty path, so Dart can say so.
    private var fileChannel: MethodChannel? = null
    private val pendingFiles = ArrayList<HashMap<String, String>>()

    private fun readFile(i: Intent?) {
        if (i != null && (i.action == Intent.ACTION_SEND || i.action == Intent.ACTION_SEND_MULTIPLE)) { readShared(i); return }
        if (i == null || i.action != Intent.ACTION_VIEW) return
        if ((i.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return
        val uri = i.data ?: return
        val scheme = uri.scheme?.lowercase() ?: return
        if (scheme != "content" && scheme != "file") return
        val mime = i.type ?: contentResolver.getType(uri)
        val name = incomingName(uri, mime)
        val item = hashMapOf("name" to name, "path" to (copyIncoming(uri, name)?.absolutePath ?: ""))
        // Cleared so a re-created activity does not deliver the same file again.
        i.data = null
        pendingFiles.add(item)
        fileChannel?.invokeMethod("opened", item, object : MethodChannel.Result {
            override fun success(result: Any?) { pendingFiles.remove(item) }
            override fun error(code: String, message: String?, details: Any?) {}
            override fun notImplemented() {}
        })
    }

    // A contact shared to Cache from the share menu (ACTION_SEND or ACTION_SEND_MULTIPLE; the manifest offers Cache for vCard types
    // only). Each shared URI is copied and offered exactly as an opened file is. Some contacts apps send the card as text in
    // EXTRA_TEXT instead of a stream: vCard text is written to contact.vcf and offered the same way.
    @Suppress("DEPRECATION") // the typed getParcelableExtra calls exist from API 33; below that the old calls are the only ones
    private fun readShared(i: Intent) {
        if ((i.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return
        val uris = ArrayList<Uri>()
        if (i.action == Intent.ACTION_SEND_MULTIPLE) {
            val list = if (Build.VERSION.SDK_INT >= 33) i.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                       else i.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
            if (list != null) uris.addAll(list)
        } else {
            val one = if (Build.VERSION.SDK_INT >= 33) i.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                      else i.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
            if (one != null) uris.add(one)
        }
        for (uri in uris) {
            val scheme = uri.scheme?.lowercase() ?: continue
            if (scheme != "content" && scheme != "file") continue
            val mime = i.type ?: contentResolver.getType(uri)
            val name = incomingName(uri, mime)
            offerFile(hashMapOf("name" to name, "path" to (copyIncoming(uri, name)?.absolutePath ?: "")))
        }
        if (uris.isEmpty()) {
            val text = i.getStringExtra(Intent.EXTRA_TEXT)
            if (text != null && text.trimStart().startsWith("BEGIN:VCARD", ignoreCase = true)) {
                offerFile(hashMapOf("name" to "contact.vcf", "path" to (writeIncomingText("contact.vcf", text)?.absolutePath ?: "")))
            }
        }
        // Cleared so a re-created activity does not deliver the same share again.
        i.removeExtra(Intent.EXTRA_STREAM)
        i.removeExtra(Intent.EXTRA_TEXT)
    }

    // The same hold-and-push as an opened file gets in readFile: held until Dart takes it, and pushed to a running Dart.
    private fun offerFile(item: HashMap<String, String>) {
        pendingFiles.add(item)
        fileChannel?.invokeMethod("opened", item, object : MethodChannel.Result {
            override fun success(result: Any?) { pendingFiles.remove(item) }
            override fun error(code: String, message: String?, details: Any?) {}
            override fun notImplemented() {}
        })
    }

    // Shared text written to a file in the same place copyIncoming writes (a fresh folder under cache/incoming).
    private fun writeIncomingText(name: String, text: String): File? {
        try {
            val folder = File(File(cacheDir, "incoming"), System.nanoTime().toString())
            if (!folder.mkdirs()) return null
            val file = File(folder, name)
            file.writeText(text)
            return file
        } catch (e: Exception) {
            return null
        }
    }

    // The file's name as the sender gives it (or the URI's last part), safe to use as a file name, with an extension the Dart side
    // can route on when the name has none and the type says what it is.
    private fun incomingName(uri: Uri, mime: String?): String {
        var raw: String? = null
        if (uri.scheme == "content") {
            try {
                contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                    if (c.moveToFirst()) raw = c.getString(0)
                }
            } catch (e: Exception) {}
        }
        var name = (raw ?: uri.lastPathSegment ?: "file").substringAfterLast('/')
        name = name.map { if (it.isLetterOrDigit() || it == '.' || it == '-' || it == '_' || it == ' ') it else '_' }.joinToString("").take(100)
        if (name.isEmpty()) name = "file"
        if (!name.contains('.')) {
            name += when (mime) {
                "application/gpx+xml" -> ".gpx"
                "application/vnd.google-earth.kml+xml" -> ".kml"
                "text/markdown", "text/x-markdown" -> ".md"
                "text/vcard", "text/x-vcard" -> ".vcf"
                else -> ""
            }
        }
        return name
    }

    private fun copyIncoming(uri: Uri, name: String): File? {
        try {
            // A file: URI that points into this app's own private folders is never read (another app could aim it there).
            if (uri.scheme == "file") {
                val target = File(uri.path ?: return null).canonicalPath
                if (target.startsWith(File(applicationInfo.dataDir).canonicalPath) || target.startsWith("/data/")) return null
            }
            val root = File(cacheDir, "incoming")
            // Copies left by earlier opens (Dart removes its own after it imports) are cleared after a day.
            root.listFiles()?.forEach { if (System.currentTimeMillis() - it.lastModified() > 24L * 3600 * 1000) it.deleteRecursively() }
            val folder = File(root, System.nanoTime().toString())
            if (!folder.mkdirs()) return null
            val copy = File(folder, name)
            val limit = 64L * 1024 * 1024
            val input = contentResolver.openInputStream(uri) ?: return null
            input.use { src ->
                copy.outputStream().use { dst ->
                    val buf = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        val n = src.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > limit) { folder.deleteRecursively(); return null }
                        dst.write(buf, 0, n)
                    }
                }
            }
            return copy
        } catch (e: Exception) {
            return null
        }
    }

    // A tap on a guidance notification (OpenMaps.kt): the Maps tab. Held until Dart takes it (a cold start) and also pushed to a
    // running Dart on the co.cache/open channel (lib/nav/open_maps.dart).
    private var openChannel: MethodChannel? = null
    private var pendingOpen: Any? = null  // "maps", or a map (what, lat, lon, query) for a geo: link opened here

    private fun readOpen(i: Intent?) {
        if (!OpenMaps.wants(i)) return
        // Cleared so a re-created activity does not open the Maps tab again.
        i!!.removeExtra(OpenMaps.EXTRA)
        pendingOpen = OpenMaps.MAPS
        openChannel?.invokeMethod("open", OpenMaps.MAPS, object : MethodChannel.Result {
            override fun success(result: Any?) { pendingOpen = null }
            override fun error(code: String, message: String?, details: Any?) {}
            override fun notImplemented() {}
        })
    }

    // A geo: link with no car connected (Cache picked from "Open with"): the Maps tab, with the search or the point. Held until
    // Dart takes it, and pushed to a running Dart on the co.cache/open channel.
    private fun openGeo(v: GeoView) {
        val (lat, lon, query) = when (v) {
            is GeoView.Search -> Triple(v.lat, v.lon, v.query)
            is GeoView.Point -> Triple(v.req.lat, v.req.lon, v.req.query)
        }
        val what = hashMapOf<String, Any?>("what" to OpenMaps.MAPS, "lat" to lat, "lon" to lon, "query" to query)
        pendingOpen = what
        openChannel?.invokeMethod("open", what, object : MethodChannel.Result {
            override fun success(result: Any?) { pendingOpen = null }
            override fun error(code: String, message: String?, details: Any?) {}
            override fun notImplemented() {}
        })
    }

    override fun onNewIntent(intent: Intent) {
        // A navigation request (Android Auto's NAVIGATE with a "geo:" address; the filter is on this activity because Android
        // Auto asks for it there, src/car/AndroidManifest.xml): the car session takes it when a car is connected, otherwise it
        // is dropped. Flutter never sees it: it would read the address as a page to open, and the app has no such pages.
        if (NavIntent.fromPhone(intent, ::openGeo)) return
        super.onNewIntent(intent)
        readBenchExtras(intent)
        readLink(intent)
        readFile(intent)
        readOpen(intent)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        SharedEngine.activityStarted()
        // The same when the request is what started this activity: the app opens as from its icon.
        if (NavIntent.fromPhone(intent, ::openGeo)) intent = NavIntent.plainLaunch(intent)
        super.onCreate(savedInstanceState)
        readBenchExtras(intent)
        readLink(intent)
        readFile(intent)
        readOpen(intent)
        // Observe, but do not consume, the insets Flutter needs for safe areas and text input.
        ViewCompat.setOnApplyWindowInsetsListener(window.decorView) { view, insets ->
            val keyboardNow = insets.isVisible(WindowInsetsCompat.Type.ime())
            if (keyboardVisible && !keyboardNow) {
                view.removeCallbacks(restoreSystemBars)
                // Android prevents hiding navigation for one second after text input ends.
                view.postDelayed(restoreSystemBars, 1100)
            }
            keyboardVisible = keyboardNow
            insets
        }
    }

    // One engine for the phone screen and the car screen (Android Auto, see car/SharedEngine.kt): guidance runs once, in Dart.
    override fun provideFlutterEngine(context: Context): FlutterEngine = SharedEngine.obtain(context)

    // The engine never goes with this activity: it is kept for the life of the process, and the next phone screen or car
    // session attaches to the same running app (car/SharedEngine.kt says why). Flutter asks this more than once, so it only
    // answers; cleanUpFlutterEngine tells the engine's keeper that this screen has let go.
    override fun shouldDestroyEngineWithHost(): Boolean = false

    // Leaving with adds pending starts the foreground service that carries them on (fgs/FgsAddArm.kt). Home comes here; Back at the
    // root finishes the activity (onPause sees it); the app switcher (Recents) may give only a pause, so a pause that does not get
    // its window focus back soon counts; and the stop is the last chance. All while Cache is still just leaving, as Android 12 requires.
    private val leaveCheck = Runnable { if (!hasWindowFocus() && !isFinishing) FgsAddArm.onLeave(this, FgsAddArm.Leave.PAUSED) }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        FgsAddArm.onLeave(this, FgsAddArm.Leave.HINT)
    }

    override fun onPause() {
        GroupLocationRestore.setInFront(false)
        super.onPause()
        if (isFinishing) FgsAddArm.onLeave(this, FgsAddArm.Leave.HINT) else window.decorView.postDelayed(leaveCheck, 1500)
    }

    override fun onResume() {
        GroupLocationRestore.cacheResumed()
        GroupLocationRestore.setInFront(true)
        super.onResume()
        window.decorView.removeCallbacks(leaveCheck)
        FgsAddArm.resumed()
    }

    override fun onStop() {
        super.onStop()
        FgsAddArm.onLeave(this, FgsAddArm.Leave.STOP)
    }

    // The app's own launches (the file picker, a permission prompt) make a leave hint that is not the person leaving.
    override fun startActivityForResult(intent: Intent, requestCode: Int, options: Bundle?) {
        FgsAddArm.noteInternalLaunch()
        super.startActivityForResult(intent, requestCode, options)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) window.decorView.post(restoreSystemBars)
    }

    private fun applySystemBars() {
        if (!systemBarsConfigured || keyboardVisible || isFinishing) return
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        controller.hide(WindowInsetsCompat.Type.navigationBars())
        if (hideStatusBar) controller.hide(WindowInsetsCompat.Type.statusBars())
        else controller.show(WindowInsetsCompat.Type.statusBars())
    }

    private var memoryChannel: MethodChannel? = null
    private var routeSnapshot: RouteSnapshot? = null
    private var pending: MethodChannel.Result? = null
    private var pendingNotifications: MethodChannel.Result? = null
    // The answer owed for "backgroundLocation": the system page for "Allow all the time" is open until the person comes back.
    private var pendingBackgroundLocation: MethodChannel.Result? = null
    private var pendingLock: MethodChannel.Result? = null

    // Recent Android versions let the user switch network access (INTERNET) off, and an app updated from a build
    // that never asked for it does not get it; opening even the map's tile server port on this phone then fails.
    // The map screen asks through this channel when that happens.
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        linkChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "co.cache/link").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "take" -> {
                        val link = pendingLink
                        pendingLink = null
                        result.success(link)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        fileChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "co.cache/file").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "take" -> {
                        val held = ArrayList(pendingFiles)
                        pendingFiles.clear()
                        result.success(held)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        openChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "co.cache/open").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "take" -> {
                        val open = pendingOpen
                        pendingOpen = null
                        result.success(open)
                    }
                    else -> result.notImplemented()
                }
            }
            // A request this activity was (re)created with while Dart already runs (the shared engine: Dart took at its own start,
            // not now): pushed as well. Dart not listening yet answers notImplemented and the request stays for its take.
            pendingOpen?.let { open ->
                it.invokeMethod("open", open, object : MethodChannel.Result {
                    override fun success(result: Any?) { if (pendingOpen === open) pendingOpen = null }
                    override fun error(code: String, message: String?, details: Any?) {}
                    override fun notImplemented() {}
                })
            }
        }
        systemUiChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "co.cache/system_ui").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "apply" -> {
                        hideStatusBar = call.argument<Boolean>("hideStatusBar") == true
                        systemBarsConfigured = true
                        window.decorView.post(restoreSystemBars)
                        result.success(null)
                    }
                    // Turn-by-turn guidance keeps the screen on (lib/nav/guidance_wakelock.dart). The flag only holds while
                    // this window is shown, so the background lets the screen sleep as usual.
                    "keepScreenOn" -> {
                        if (call.argument<Boolean>("on") == true) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        // The phone's own screen lock, asked before a device is unlinked (lib/platform/device_lock.dart): "ok", "cancelled", or
        // "none" when no lock is set. The system's confirm-credential screen, so no extra package.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "co.cache/device_lock")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "confirm" -> confirmDeviceLock(call.argument<String>("title"), call.argument<String>("description"), result)
                    "available" -> result.success((getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isDeviceSecure)
                    else -> result.notImplemented()
                }
            }
        FgsAddArm.attach(this, flutterEngine.dartExecutor.binaryMessenger)
        CprBeat.attach(this, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "co.cache/network_access")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "request" -> {
                        if (pending != null) {
                            result.success(false)
                        } else {
                            pending = result
                            FgsAddArm.noteInternalLaunch()
                            requestPermissions(arrayOf(Manifest.permission.INTERNET), REQUEST_CODE)
                        }
                    }
                    "notifications" -> {
                        // Android 13 and later: the guidance notification only shows once this is allowed.
                        if (Build.VERSION.SDK_INT < 33 || notificationsGranted()) {
                            result.success(true)
                        } else if (pendingNotifications != null) {
                            result.success(false)
                        } else {
                            pendingNotifications = result
                            // Remembered: Android 13 and later report a refused permission the same as one never asked, and the Groups offer
                            // must not come back after a no.
                            getSharedPreferences(NOTIFY_PREFS, MODE_PRIVATE).edit().putBoolean(NOTIFY_ASKED, true).apply()
                            FgsAddArm.noteInternalLaunch()
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_CODE_NOTIFICATIONS)
                        }
                    }
                    // "Allow all the time" (lib/settings/location_access.dart). On Android 11 (SDK 30) and later a background permission
                    // asked together with the foreground ones is dropped, so it is asked ALONE, after foreground location is granted;
                    // Android then shows its settings page and answers when the person returns. Below SDK 30 the old combined request
                    // in Dart is right: "unsupported".
                    "backgroundLocation" -> {
                        if (Build.VERSION.SDK_INT < 30) {
                            result.success("unsupported")
                        } else if (backgroundLocationGranted()) {
                            result.success("granted")
                        } else if (!foregroundLocationGranted() || pendingBackgroundLocation != null) {
                            result.success("denied")
                        } else {
                            pendingBackgroundLocation = result
                            FgsAddArm.noteInternalLaunch()
                            requestPermissions(arrayOf(Manifest.permission.ACCESS_BACKGROUND_LOCATION), REQUEST_CODE_BACKGROUND_LOCATION)
                        }
                    }
                    // Where the permission stands, without asking (lib/nav/notification_access.dart): the Groups screens explain
                    // notifications first only when the system would still ask.
                    "notificationStatus" -> result.success(
                        if (Build.VERSION.SDK_INT < 33 || notificationsGranted()) "allowed"
                        else if (getSharedPreferences(NOTIFY_PREFS, MODE_PRIVATE).getBoolean(NOTIFY_ASKED, false)) "notAllowed"
                        else "notAsked"
                    )
                    else -> result.notImplemented()
                }
            }
        // The device's free memory (lib/platform/memory.dart): the model loads only when it fits what is free now, and is let go
        // when Android says memory is low.
        // The memory channel is answered by the engine (MemoryAnswers, set in car/SharedEngine.kt); this screen only sends the
        // system's "trim" on it.
        memoryChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MemoryAnswers.CHANNEL)
        // The bench's options (test APK only; nothing in the release build).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cache/bench")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Only what was given: no "preread_mbps" key when the extra is absent, and never in the release build.
                    "get" -> {
                        val out = mutableMapOf<String, Any>("testApk" to BuildConfig.TEST_APK)
                        val mbps = benchPrereadMbps
                        if (BuildConfig.TEST_APK && mbps != null) out["preread_mbps"] = mbps
                        val days = benchDateOffsetDays
                        if (BuildConfig.TEST_APK && days != null) out["date_offset_days"] = days
                        val ub = benchUbatch
                        if (BuildConfig.TEST_APK && ub != null) out["cache_ubatch"] = ub
                        val et = benchEmbedThreads
                        if (BuildConfig.TEST_APK && et != null) out["cache_embed_threads"] = et
                        // LiteRT build only: the last explicit choice (default cpu), also when this launch gave no extra.
                        if (BuildConfig.CACHE_LITERT) out["cache_litert_backend"] = liteRtBackend()
                        result.success(out)
                    }
                    else -> result.notImplemented()
                }
            }
        // What this build was made with (cache/build) is answered by the engine itself, with or without this activity
        // (car/SharedEngine.kt).
        if (BuildConfig.CACHE_LITERT) liteRtRegister(flutterEngine)
        // The whole-route picture during guidance (RouteSnapshot.kt).
        routeSnapshot =RouteSnapshot(this, flutterEngine.dartExecutor.binaryMessenger)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        window.decorView.removeCallbacks(restoreSystemBars)
        systemUiChannel?.setMethodCallHandler(null)
        systemUiChannel = null
        memoryChannel = null
        // The engine outlives this activity: let go of the handlers that need the activity (the next one sets its own).
        linkChannel?.setMethodCallHandler(null)
        linkChannel = null
        openChannel?.setMethodCallHandler(null)
        openChannel = null
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cache/bench").setMethodCallHandler(null)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "co.cache/network_access").setMethodCallHandler(null)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "co.cache/device_lock").setMethodCallHandler(null)
        pendingLock?.success("cancelled")
        pendingLock = null
        pendingBackgroundLocation?.success("denied")
        pendingBackgroundLocation = null
        FgsAddArm.detach(flutterEngine.dartExecutor.binaryMessenger)
        CprBeat.detach(this, flutterEngine.dartExecutor.binaryMessenger)
        routeSnapshot?.dispose()
        routeSnapshot = null
        super.cleanUpFlutterEngine(flutterEngine)
        SharedEngine.activityEnded()
    }


    private fun releaseMulticast() = MulticastHold.release()

    // A backstop: the lock never outlives the screen that took it, unless the connection service keeps Reticulum running
    // without the screen (MulticastHold is the process's, so Dart's release still reaches it).
    override fun onDestroy() {
        if (!ConnectionKeepService.running && !SharedLocationService.groupSharingRunning) releaseMulticast()
        super.onDestroy()
    }

    // Android's word that memory is short (the level, and the memory now): the app lets the model go when it is, so it is not
    // the one killed. Delivered on top of what Flutter does with it.
    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        memoryChannel?.invokeMethod("trim", mapOf("level" to level) + MemoryAnswers.memory(this))
    }

    // Battery and heat (co.cache/battery) are answered by the cache_device plugin, in every engine.

    @Suppress("DEPRECATION") // the intent still works on every API; androidx.biometric is not in this app, and none is added
    private fun confirmDeviceLock(title: String?, description: String?, result: MethodChannel.Result) {
        if (pendingLock != null) {
            result.success("cancelled")
            return
        }
        val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        val intent = if (keyguard.isDeviceSecure) keyguard.createConfirmDeviceCredentialIntent(title, description) else null
        if (intent == null) {
            result.success("none")
            return
        }
        pendingLock = result
        // startActivityForResult below already tells FgsAddArm this leave is the app's own.
        @Suppress("DEPRECATION")
        startActivityForResult(intent, REQUEST_CODE_LOCK)
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_CODE_LOCK) {
            pendingLock?.success(if (resultCode == Activity.RESULT_OK) "ok" else "cancelled")
            pendingLock = null
        }
    }

    private fun backgroundLocationGranted() =
        checkSelfPermission(Manifest.permission.ACCESS_BACKGROUND_LOCATION) == PackageManager.PERMISSION_GRANTED

    private fun foregroundLocationGranted() =
        checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED ||
            checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED

    private fun notificationsGranted() =
        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    private fun granted() =
        checkSelfPermission(Manifest.permission.INTERNET) == PackageManager.PERMISSION_GRANTED

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, permissions, results)
        if (code == REQUEST_CODE) {
            pending?.success(granted())
            pending = null
        }
        if (code == REQUEST_CODE_BACKGROUND_LOCATION) {
            pendingBackgroundLocation?.success(if (backgroundLocationGranted()) "granted" else "denied")
            pendingBackgroundLocation = null
        }
        if (code == REQUEST_CODE_NOTIFICATIONS) {
            pendingNotifications?.success(Build.VERSION.SDK_INT < 33 || notificationsGranted())
            pendingNotifications = null
        }
    }

    companion object {
        private const val REQUEST_CODE = 4210
        private const val REQUEST_CODE_NOTIFICATIONS = 4211
        /** Where it is remembered that the notification permission was asked (Android 13+ reports a refusal as "not asked"). */
        private const val NOTIFY_PREFS = "cache_notifications"
        private const val NOTIFY_ASKED = "asked"
        private const val REQUEST_CODE_LOCK = 4212
        private const val REQUEST_CODE_BACKGROUND_LOCATION = 4213
    }
}
