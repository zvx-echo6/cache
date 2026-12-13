package com.happylittlellc.cache.car

import android.content.Context
import android.graphics.Canvas
import android.graphics.Rect
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.View
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * The View that lays Cache's pieces (the route mini map and the climb) over the car map (see CarMapRenderer's header). It paints
 * [CarOverlayPainter] and does nothing else: no touch. New figures are shown in steps, at most once every
 * [MIN_STEP_MS], so the pieces never flicker or tween while the car moves. The route overview screen hides them, and they
 * are there only while the trip is guiding: when it stops they go at once, without waiting for the next step. A piece
 * also appears at once when its data first arrives; only the figures of a piece already showing wait for the step.
 *
 * Whether the pieces are on this car's screen at all is the screen's class, measured from the areas the car reports
 * ([CarOverlayPainter.extrasMeasure]): never on a small screen, always on a big one, and on an in-between one except while
 * the phone's drive screen is showing (the trip's `overlay.phoneDrive`). The one thing here that moves is that change: both
 * pieces fade together, after one pause ([CarExtrasFade]). On the first frame of a drive, and with the first areas of a car
 * session, the pieces are simply there or not, with one exception: on an in-between screen they are held back for
 * [DRIVE_START_SETTLE_MS] after a drive starts, until the phone has said whether its drive screen is showing, and then fade
 * in (no pause) only if it is not. When the car's free room changes so that the pieces would move or go, they fade out
 * where they are, and fade in at the new place if the new room carries them.
 *
 * The class is measured once for each steady area ([CarOverlayPainter.steadyArea]) and kept while that stays the same:
 * the host's buttons hiding and showing during a drive change the stable area it reports, but not the steady one.
 */
class CarOverlayView(context: Context, private val density: Float) : View(context) {
    private val main = Handler(Looper.getMainLooper())
    private var width = 0
    private var height = 0
    private var visible: Rect? = null
    private var stable: Rect? = null
    private var overview = false
    private var shown: CarTrip = CarTrip.EMPTY
    private var pending: CarTrip? = null
    private var lastStepAt = 0L
    private var waiting = false
    private var waitingVisible: Rect? = null
    private var waitingStable: Rect? = null

    /** The screen's class for the areas in use, and whether the latest trip is guiding and says the phone's drive screen shows
     * (taken from every trip at once, not at the three-second step). */
    private var extras = CarExtrasClass.SMALL
    private var guidingNow = false
    private var phoneDrive = false
    private val fade = CarExtrasFade()

    /** Which road-note card shows, and for how long (hazard over callout, about ten seconds): the car keeps that time itself,
     * since the phone pushes a trip only when something changes. The chip is the trip's own (CarOverlayPainter.drawNotes). */
    private val cards = CarCardClock()
    private val cardTick = Runnable {
        invalidate()
        scheduleCard()
    }
    private var said = false

    /** The steady area and the surface the class was last measured on: the class is kept while they stay the same. */
    private var measuredOn: Rect? = null
    private var measuredW = 0
    private var measuredH = 0

    /** True for [DRIVE_START_SETTLE_MS] after a drive starts: on an in-between screen the pieces are held back meanwhile. */
    private var startSettling = false

    private val startSettled = Runnable {
        startSettling = false
        // Areas waiting to be taken, or to be taken once the pieces have faded out, set the pieces themselves then.
        if (guidingNow && !waiting && !swapping) {
            fade.want(onCar(), SystemClock.elapsedRealtime(), pause = false)
            schedule()
        }
    }

    /** Whether the pieces are wanted on the car now: the class and the phone's drive screen, except on an in-between screen
     * in the first moment of a drive, when the phone's word on its drive screen may still be on its way. */
    private fun onCar(): Boolean =
        if (startSettling && extras == CarExtrasClass.IN_BETWEEN) false else extras.onCar(phoneDrive)

    /** Called with the class's word for the phone ([CarExtrasClass.carries]) when the car's areas first give a class during
     * a drive, and again when the class changes; once for each, never for a frame or a trip update. Each drive says it anew. */
    var onCarries: ((String) -> Unit)? = null
    private var toldCarries: String? = null

    private fun tellCarries() {
        // A class exists once the car has reported its stable area; before that there is nothing to say.
        if (!guidingNow || stable == null) return
        val word = extras.carries
        if (word == toldCarries) return
        toldCarries = word
        onCarries?.invoke(word)
    }

    /** Areas that change the layout or take the pieces away, waiting for the pieces to have faded out where they are. */
    private var swapping = false
    private var swapVisible: Rect? = null
    private var swapStable: Rect? = null

    private val settle = Runnable {
        if (waiting) {
            waiting = false
            val now = SystemClock.elapsedRealtime()
            if (guidingNow && fade.alpha(now) > 0f) {
                // The pieces are showing: they fade out first, then the new areas are taken (step).
                swapping = true
                swapVisible = waitingVisible
                swapStable = waitingStable
                fade.want(false, now, pause = false)
                schedule()
            } else {
                take(waitingVisible, waitingStable)
                if (guidingNow) fade.want(onCar(), now, pause = false)
                schedule()
            }
        }
    }

    /** Redraws while a fade runs (about thirty times a second, as the map is drawn) and once when a pause ends; nothing is
     * scheduled while nothing is going to change. */
    private val tick = Runnable {
        step(SystemClock.elapsedRealtime())
        invalidate()
        schedule()
    }

    /** Draws again when a card's time runs out; nothing is scheduled while no card is waiting on its time. */
    private fun scheduleCard() {
        main.removeCallbacks(cardTick)
        val wait = cards.nextIn(SystemClock.elapsedRealtime()) ?: return
        main.postDelayed(cardTick, wait + 1L)
    }

    private fun schedule() {
        main.removeCallbacks(tick)
        val wait = fade.nextIn(SystemClock.elapsedRealtime()) ?: return
        main.postDelayed(tick, max(wait, FRAME_MS))
    }

    /** Areas waiting for the pieces to be gone are taken once they are, and the pieces fade in there if that room has them. */
    private fun step(now: Long) {
        if (swapping && fade.alpha(now) <= 0f) {
            swapping = false
            take(swapVisible, swapStable)
            if (guidingNow) fade.want(onCar(), now, pause = false)
        }
    }

    private fun take(v: Rect?, s: Rect?) {
        visible = v
        stable = s
        val w = surfaceW()
        val h = surfaceH()
        val steady = CarOverlayPainter.steadyArea(w, h, v, density, s)
        if (steady != measuredOn || w != measuredW || h != measuredH) {
            measuredOn = steady
            measuredW = w
            measuredH = h
            val m = CarOverlayPainter.extrasMeasure(w, h, v, density, s)
            if (m.cls != extras || (s != null && !said)) {
                said = s != null
                Log.i(TAG, "car extras: ${m.cls} (they ${if (m.fits) "fit" else "do not fit"}; ${m.extrasPx.roundToInt()} px of ${m.freePx.roundToInt()} px free map, ${(m.share * 100).roundToInt()} %; measured on ${steady.toShortString()}, stable area ${s?.toShortString()})")
            }
            extras = m.cls
        }
        tellCarries()
        invalidate()
    }

    private fun surfaceW() = if (width > 0) width else getWidth()

    private fun surfaceH() = if (height > 0) height else getHeight()

    private val flush = Runnable {
        pending?.let { shown = it }
        pending = null
        lastStepAt = SystemClock.elapsedRealtime()
        invalidate()
    }

    init {
        isClickable = false
        isFocusable = false
        setWillNotDraw(false)
    }

    fun setSurfaceSize(w: Int, h: Int) {
        width = w
        height = h
    }

    /**
     * The host's two areas: [visible] is free of the host's parts, the camera places the vehicle in [stable]
     * (CarOverlayPainter.layout).
     *
     * Areas that keep the layout (one box or split) are taken at once, as are the first ones of a car session, up to the
     * first stable area. Areas that would CHANGE the layout are held back for [AREA_SETTLE_MS]: the host reports another
     * stable area for a moment when something of its own covers the guidance screen (a screen swapped and swapped back, a
     * message), and the pieces must not jump across the screen and back for that. If areas with the present layout come
     * back within that time nothing changes on the screen; if the new ones stay, the layout switches once: the pieces fade
     * out where they are and fade in at their new place, or stay away where the new room is too small for them. Areas that
     * take the pieces away or bring them back (the screen's class to or from small) are held and faded the same way.
     */
    fun setAreas(visible: Rect?, stable: Rect?) {
        val v = visible?.let { Rect(it) }
        val s = stable?.let { Rect(it) }
        main.removeCallbacks(settle)
        val now = SystemClock.elapsedRealtime()
        // Areas that arrive while others wait for the pieces to fade out take their place.
        val wasSwapping = swapping
        swapping = false
        val first = this.stable == null
        if (!first && changesLayout(v, s)) {
            waitingVisible = v
            waitingStable = s
            waiting = true
            main.postDelayed(settle, AREA_SETTLE_MS)
            if (guidingNow) fade.want(onCar(), now, pause = false)
            schedule()
            return
        }
        waiting = false
        take(v, s)
        if (guidingNow) {
            // The first areas of a car session: there or not, at once. Later ones that keep the layout: the class may have
            // gone between big and in-between, which is a change like the phone's and waits its pause.
            if (first) fade.snap(onCar()) else fade.want(onCar(), now, pause = !wasSwapping)
        }
        schedule()
    }

    /** Whether new areas would move the pieces (another layout) or take them away or bring them back (small or not). */
    private fun changesLayout(v: Rect?, s: Rect?): Boolean {
        if (modeOf(v, s) != modeOf(this.visible, this.stable)) return true
        val small = CarOverlayPainter.extrasMeasure(surfaceW(), surfaceH(), v, density, s).cls == CarExtrasClass.SMALL
        return small != (extras == CarExtrasClass.SMALL)
    }

    private fun modeOf(visible: Rect?, stable: Rect?): CarOverlayMode =
        CarOverlayPainter.modeFor(stable ?: visible ?: Rect(0, 0, width, height), density)

    /** The route overview screen is up (CarMapRenderer.setOverview): the pieces are not drawn while it is. */
    fun setOverview(on: Boolean) {
        if (overview == on) return
        overview = on
        invalidate()
    }

    /** [now]: show it at once (the first trip); otherwise in the next step. New colors (the phone's theme changed) are shown at
     * once too. A trip that is not guiding is never held back for a step: the pieces of the route that ended go in this frame,
     * and no waiting step can bring them back. */
    fun setTrip(t: CarTrip, now: Boolean) {
        cards.update(t, SystemClock.elapsedRealtime())
        scheduleCard()
        val recolored = (pending ?: shown).palette != t.palette
        // The phone's drive screen, and the drive itself. A drive's first frame has the pieces or has not (on an in-between
        // screen: not, for the first moment, see onCar); after that a change waits its pause and fades.
        val started = t.guiding && !guidingNow
        guidingNow = t.guiding
        phoneDrive = t.overlay.phoneDrive
        if (!t.guiding) {
            startSettling = false
            main.removeCallbacks(startSettled)
        }
        if (!t.guiding) toldCarries = null else tellCarries()
        if (started) {
            // The phone says its drive screen is showing only once guidance runs and that screen is built, a moment after
            // the car's first guiding frame; the pieces must not show on an in-between screen and go again for that.
            startSettling = true
            main.removeCallbacks(startSettled)
            main.postDelayed(startSettled, DRIVE_START_SETTLE_MS)
            fade.snap(onCar())
        } else if (t.guiding && !swapping) {
            fade.want(onCar(), SystemClock.elapsedRealtime())
        }
        schedule()
        if (!t.guiding) {
            main.removeCallbacks(flush)
            pending = null
            val was = shown.guiding
            shown = t
            if (was || recolored) invalidate()
            return
        }
        val elapsed = SystemClock.elapsedRealtime() - lastStepAt
        // A piece whose data has just arrived is shown at once, not at the next step: after Start the first guiding trip
        // carries no route shape yet, and holding the one that does for a step left the pieces out for about three seconds.
        val appears = pieces(t) and pieces(shown).inv() != 0
        if (now || recolored || appears || elapsed >= MIN_STEP_MS) {
            main.removeCallbacks(flush)
            pending = t
            flush.run()
        } else {
            pending = t
            main.removeCallbacks(flush)
            main.postDelayed(flush, MIN_STEP_MS - elapsed)
        }
    }

    fun stop() {
        main.removeCallbacks(flush)
        main.removeCallbacks(settle)
        main.removeCallbacks(tick)
        main.removeCallbacks(cardTick)
        main.removeCallbacks(startSettled)
    }

    override fun onDraw(canvas: Canvas) = paint(canvas)

    /** What onDraw paints (its own function so a test can paint the View's present state onto a bitmap). */
    fun paint(canvas: Canvas) {
        val now = SystemClock.elapsedRealtime()
        step(now)
        val a = fade.alpha(now)
        if (a <= 0f) return
        if (a >= 1f) {
            CarOverlayPainter.draw(canvas, shown, surfaceW(), surfaceH(), visible, density, stable, overview, card = cards.card(now))
            return
        }
        // Part of the way through a fade: both pieces together, as one picture at that opacity.
        val layer = canvas.saveLayerAlpha(null, (a * 255f).roundToInt())
        CarOverlayPainter.draw(canvas, shown, surfaceW(), surfaceH(), visible, density, stable, overview, card = cards.card(now))
        canvas.restoreToCount(layer)
    }

    companion object {
        /** The most often the pieces change. */
        const val MIN_STEP_MS = 3000L

        /** How long areas that would change the layout must hold before they do. On the car simulator the host showed
         * another screen for 0.2 to 0.5 s when it swapped the guidance screen out and back; one second is twice the
         * longest of those, and short enough that a change that is meant (the host's split view) follows promptly. */
        const val AREA_SETTLE_MS = 1000L

        /** How long the pieces are held back on an in-between screen after a drive starts, for the phone's first word on its
         * drive screen to arrive (it comes once guidance runs and the phone's drive screen is built: on the car simulator
         * within about a tenth of a second of the car's first guiding frame). If the phone says it is showing within this
         * time the pieces never appear; otherwise they fade in, without the pause, when it ends. */
        const val DRIVE_START_SETTLE_MS = 1000L

        /** Between two redraws of a fade: thirty a second, as the car's map is drawn. */
        const val FRAME_MS = 33L

        private const val TAG = "CacheCarMap"

        const val PIECE_MINI_MAP = 1
        const val PIECE_CLIMB = 2
        const val PIECE_NOTES = 4

        /** Which pieces [t] has the data for (as CarOverlayPainter.draw decides), as bits. */
        fun pieces(t: CarTrip): Int {
            if (!t.guiding) return 0
            val mini = if (t.overview != null) PIECE_MINI_MAP else 0
            val climb = if (t.climb != null && !t.arrived) PIECE_CLIMB else 0
            val notes = if (t.section != null || t.callout != null || t.hazard != null) PIECE_NOTES else 0
            return mini or climb or notes
        }
    }
}
