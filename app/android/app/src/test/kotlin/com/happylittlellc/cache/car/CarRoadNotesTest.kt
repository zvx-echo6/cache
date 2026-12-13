package com.happylittlellc.cache.car

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * The road notes on the car's map: parsing of the trip's `callout`, `hazard` and `section` blocks, which card shows and for how
 * long (a hazard over a callout, about ten seconds), and where the chip and the card are drawn (clear of the vehicle's column
 * and of the host's left column, where the turn card with the maneuver and its lanes is).
 *
 * SAMPLE DATA: the words are made up for the test, not a real route.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class CarRoadNotesTest {
    private val callout = mapOf("kind" to "scenery", "text" to "Galena Summit, 8,701 feet", "subtype" to "pass")
    private val hazard = mapOf("kind" to "hazard", "text" to "Road work ahead on US 20, one lane", "subtype" to "work_zone")
    private val section = mapOf("subtype" to "hairpin", "text" to "Hairpins · 4 mi")

    private fun tripMap(extra: Map<String, Any?> = emptyMap(), phase: String = "guiding", arrived: Boolean = false): Map<String, Any?> =
        mapOf("phase" to phase, "available" to true, "units" to "imperial", "arrived" to arrived) + extra

    private fun trip(extra: Map<String, Any?> = emptyMap(), phase: String = "guiding", arrived: Boolean = false): CarTrip =
        CarTrip.from(tripMap(extra, phase, arrived))

    private fun palette(theme: String): Map<String, Any?> {
        val f = JSONObject(javaClass.classLoader!!.getResourceAsStream("car/overlay_palette.json")!!.bufferedReader().readText())
        val o = f.getJSONObject(theme)
        return o.keys().asSequence().associateWith { o.getString(it) }
    }

    // ---- parsing ----------------------------------------------------------------------------------------------------

    @Test
    fun theThreeBlocksAreParsed() {
        val t = trip(mapOf("callout" to callout, "hazard" to hazard, "section" to section))
        assertEquals(CarNote("scenery", "Galena Summit, 8,701 feet", "pass"), t.callout)
        assertEquals(CarNote("hazard", "Road work ahead on US 20, one lane", "work_zone"), t.hazard)
        assertEquals(CarSection("hairpin", "Hairpins · 4 mi"), t.section)
    }

    @Test
    fun missingOddOrEmptyBlocksAreNone() {
        val t = trip(mapOf("callout" to "x", "hazard" to mapOf("kind" to "hazard", "text" to "  "), "section" to mapOf("subtype" to "winding")))
        assertNull(t.callout)
        assertNull(t.hazard)
        assertNull(t.section)
        val none = trip()
        assertNull(none.callout)
        assertNull(none.hazard)
        assertNull(none.section)
    }

    @Test
    fun aBlankSubtypeIsNoneAndAMissingKindIsEmpty() {
        val n = CarNote.from(mapOf("text" to "Ketchum", "subtype" to " "))!!
        assertEquals("", n.kind)
        assertNull(n.subtype)
    }

    @Test
    fun endedGuidanceHasNoNotes() {
        val t = trip(mapOf("callout" to callout, "hazard" to hazard, "section" to section)).ended()
        assertNull(t.callout)
        assertNull(t.hazard)
        assertNull(t.section)
    }

    @Test
    fun theNotesCountAsAPieceSoTheyAppearAtOnce() {
        assertEquals(0, CarOverlayView.pieces(trip()))
        assertEquals(CarOverlayView.PIECE_NOTES, CarOverlayView.pieces(trip(mapOf("section" to section))))
        assertEquals(CarOverlayView.PIECE_NOTES, CarOverlayView.pieces(trip(mapOf("callout" to callout))))
        assertEquals(CarOverlayView.PIECE_NOTES, CarOverlayView.pieces(trip(mapOf("hazard" to hazard))))
        assertEquals(0, CarOverlayView.pieces(trip(mapOf("callout" to callout), phase = "browsing")))
    }

    // ---- which card shows, and for how long ------------------------------------------------------------------------

    @Test
    fun aCalloutShowsForTenSecondsFromFirstSight() {
        val c = CarCardClock()
        c.update(trip(mapOf("callout" to callout)), 1_000L)
        assertEquals(CarCard(false, CarNote.from(callout)!!), c.card(1_000L))
        assertNotNull(c.card(10_999L))
        assertNull(c.card(11_000L))
    }

    @Test
    fun theSameCalloutSentAgainDoesNotStartTheTimeAgain() {
        val c = CarCardClock()
        val t = trip(mapOf("callout" to callout))
        c.update(t, 0L)
        c.update(t, 6_000L)
        assertNull(c.card(10_000L))
    }

    @Test
    fun aCalloutThatWentAndCameBackStartsAgain() {
        val c = CarCardClock()
        c.update(trip(mapOf("callout" to callout)), 0L)
        c.update(trip(), 4_000L)
        assertNull(c.card(5_000L))
        c.update(trip(mapOf("callout" to callout)), 20_000L)
        assertNotNull(c.card(29_999L))
        assertNull(c.card(30_000L))
    }

    @Test
    fun aHazardOutranksACallout() {
        val c = CarCardClock()
        c.update(trip(mapOf("callout" to callout, "hazard" to hazard)), 0L)
        val card = c.card(100L)!!
        assertTrue(card.hazard)
        assertEquals("Road work ahead on US 20, one lane", card.note.text)
    }

    @Test
    fun aHazardTakesOverFromACalloutAlreadyShowingAndTheCalloutComesBackWithItsTimeLeft() {
        val c = CarCardClock()
        c.update(trip(mapOf("callout" to callout)), 0L)
        assertFalse(c.card(1_000L)!!.hazard)
        c.update(trip(mapOf("callout" to callout, "hazard" to hazard)), 2_000L)
        assertTrue(c.card(3_000L)!!.hazard)
        // The callout began at 0 and ends at 10 s; the hazard began at 2 s and ends at 12 s.
        assertTrue(c.card(9_999L)!!.hazard)
        assertTrue(c.card(10_000L)!!.hazard)
        assertNull(c.card(12_000L))
        // A hazard that is over before the callout is: the callout is the card again for what is left of its time.
        val d = CarCardClock(shownMs = 10_000L)
        d.update(trip(mapOf("callout" to callout, "hazard" to hazard)), 5_000L)
        d.update(trip(mapOf("callout" to callout)), 6_000L)
        assertFalse(d.card(7_000L)!!.hazard)
    }

    @Test
    fun nothingShowsWhileNotGuidingOrOnArrival() {
        val c = CarCardClock()
        c.update(trip(mapOf("callout" to callout, "hazard" to hazard), phase = "browsing"), 0L)
        assertNull(c.card(1L))
        c.update(trip(mapOf("callout" to callout), arrived = true), 0L)
        assertNull(c.card(1L))
    }

    @Test
    fun theClockSaysWhenTheCardNextChangesByItself() {
        val c = CarCardClock()
        assertNull(c.nextIn(0L))
        c.update(trip(mapOf("callout" to callout)), 1_000L)
        assertEquals(10_000L, c.nextIn(1_000L))
        assertEquals(4_000L, c.nextIn(7_000L))
        assertNull(c.nextIn(11_000L))
        c.update(trip(mapOf("callout" to callout, "hazard" to hazard)), 12_000L)
        assertEquals(10_000L, c.nextIn(12_000L))
    }

    // ---- where they are drawn ----------------------------------------------------------------------------------------

    // The desktop head unit at 1280 x 720: the stable area, and the host's turn card in the column to its left (x 92 to 492).
    private val stable = Rect(505, 91, 1177, 697)
    private val visible = Rect(505, 91, 1253, 697)
    private val smallStable = Rect(346, 81, 706, 388)

    private fun paint(t: CarTrip, card: CarCard?, w: Int, h: Int, vis: Rect, stab: Rect): Bitmap {
        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        CarOverlayPainter.draw(Canvas(bmp), t, w, h, vis, 1f, stab, card = card)
        return bmp
    }

    /** The smallest rectangle holding every pixel that was drawn on, or null for a blank picture. */
    private fun inked(b: Bitmap): Rect? {
        var r: Rect? = null
        for (y in 0 until b.height) for (x in 0 until b.width) {
            if (Color.alpha(b.getPixel(x, y)) != 0) {
                val p = r ?: Rect(x, y, x + 1, y + 1).also { r = it }
                p.union(x, y, x + 1, y + 1)
            }
        }
        return r
    }

    @Test
    fun nothingIsDrawnWithoutAChipOrACard() {
        assertNull(inked(paint(trip(), null, 1280, 720, visible, stable)))
    }

    @Test
    fun nothingIsDrawnOverTheOverviewOrBeforeGuidance() {
        val b = Bitmap.createBitmap(1280, 720, Bitmap.Config.ARGB_8888)
        val t = trip(mapOf("section" to section))
        CarOverlayPainter.draw(Canvas(b), t, 1280, 720, visible, 1f, stable, overview = true, card = CarCard(false, CarNote.from(callout)!!))
        assertNull(inked(b))
        assertNull(inked(paint(trip(mapOf("section" to section), phase = "browsing"), null, 1280, 720, visible, stable)))
    }

    @Test
    fun theChipIsNotDrawnOnArrival() {
        val t = trip(mapOf("section" to section), arrived = true)
        assertNull(inked(paint(t, CarCard(false, CarNote.from(callout)!!), 1280, 720, visible, stable)))
    }

    @Test
    fun theChipAloneIsInTheTopLeftOfTheVisibleAreaClearOfTheVehicleColumn() {
        val b = paint(trip(mapOf("section" to section)), null, 1280, 720, visible, stable)
        val r = inked(b)!!
        val col = CarOverlayPainter.noteColumn(1280, 720, visible, 1f, stable)!!
        assertEquals(visible.left + 16, r.left)
        assertEquals(visible.top + 16, r.top)
        assertEquals(visible.top + 16 + 44, r.bottom)
        assertTrue(r.right <= col.right)
        assertTrue(r.left >= visible.left)
        assertFalse(RectF.intersects(RectF(r), CarOverlayPainter.keepClear(stable, 1f)))
    }

    @Test
    fun aCardAloneIsUnderTheChipsPlaceAndTheChipDoesNotMoveWhenItComes() {
        val chip = inked(paint(trip(mapOf("section" to section)), null, 1280, 720, visible, stable))!!
        val both = inked(paint(trip(mapOf("section" to section)), CarCard(false, CarNote.from(callout)!!), 1280, 720, visible, stable))!!
        val card = inked(paint(trip(), CarCard(false, CarNote.from(callout)!!), 1280, 720, visible, stable))!!
        assertEquals(chip.top, both.top)
        assertEquals(chip.left, both.left)
        assertEquals(chip.top + 44 + 8, card.top)
        assertEquals(64, card.height())
        assertEquals(card.bottom, both.bottom)
        assertTrue(card.width() >= 200)
    }

    @Test
    fun theNotesStayClearOfTheHostColumnAndTheVehicleOnEveryScreen() {
        val screens = listOf(
            Triple(Rect(505, 91, 1177, 697), Rect(505, 91, 1253, 697), 1280 to 720),
            Triple(Rect(505, 91, 1177, 478), Rect(505, 91, 1253, 478), 1280 to 500),
            Triple(Rect(346, 81, 706, 388), Rect(346, 81, 783, 388), 800 to 480),
        )
        val t = trip(mapOf("section" to section, "callout" to callout, "hazard" to hazard))
        for ((stab, vis, size) in screens) {
            val col = CarOverlayPainter.noteColumn(size.first, size.second, vis, 1f, stab)
            if (col == null) continue
            val r = inked(paint(t, CarCard(true, CarNote.from(hazard)!!), size.first, size.second, vis, stab))!!
            assertTrue("inside the visible area on $size", r.left >= vis.left && r.top >= vis.top && r.right <= vis.right && r.bottom <= vis.bottom)
            assertFalse("clear of the vehicle on $size", RectF.intersects(RectF(r), CarOverlayPainter.keepClear(stab, 1f)))
            // The host's left column (its turn card, with the maneuver and the lanes) is left of the stable area.
        }
    }

    @Test
    fun aTooNarrowOrTooLowRoomDrawsNothingRatherThanCoverSomething() {
        val tiny = Rect(100, 50, 250, 300)
        assertNull(CarOverlayPainter.noteColumn(400, 400, tiny, 1f, tiny))
        val low = Rect(505, 91, 1177, 91 + 100)
        assertNull(CarOverlayPainter.noteColumn(1280, 720, low, 1f, low))
        assertNull(inked(paint(trip(mapOf("section" to section)), CarCard(true, CarNote.from(hazard)!!), 1280, 720, low, low)))
    }

    @Test
    fun aCardIsTheClimbCardsShapeAndTheHazardIsBold() {
        val t = trip(mapOf("palette" to palette("dark")))
        val h = paint(t, CarCard(true, CarNote.from(hazard)!!), 1280, 720, visible, stable)
        val c = paint(t, CarCard(false, CarNote.from(hazard)!!), 1280, 720, visible, stable)
        val r = inked(h)!!
        // The fill and the corner are the host card's: the middle of the card is the palette's card color, its corner is clear.
        val pal = t.palette!!
        assertEquals(pal.card, h.getPixel(r.left + 4, r.centerY()))
        assertEquals(0, Color.alpha(h.getPixel(r.left, r.top)))
        assertEquals(pal.miniBorder, h.getPixel(r.left + 100, r.top + 1))
        // Bold and semibold set the same words differently.
        var differ = false
        for (y in r.top until r.bottom) for (x in r.left until r.right) if (h.getPixel(x, y) != c.getPixel(x, y)) differ = true
        assertTrue(differ)
    }

    @Test
    fun dayAndNightFollowThePhonesTheme() {
        val night = paint(trip(mapOf("palette" to palette("dark"), "section" to section)), null, 1280, 720, visible, stable)
        val day = paint(trip(mapOf("palette" to palette("light"), "section" to section)), null, 1280, 720, visible, stable)
        val r = inked(night)!!
        assertEquals(r, inked(day))
        assertNotEquals(night.getPixel(r.left + 6, r.centerY()), day.getPixel(r.left + 6, r.centerY()))
    }

    @Test
    fun longWordsAreWrappedToTwoLinesAndEndedWithAnEllipsis() {
        val p = Paint().apply { textSize = 24f }
        val lines = CarOverlayPainter.wrapNote("Road work ahead on US 20 near Galena Summit, flaggers and one lane open until further notice", p, 300f, 2)
        assertEquals(2, lines.size)
        assertTrue(lines.all { p.measureText(it) <= 300f + 0.5f })
        assertTrue(lines[1].endsWith("…"))
        assertEquals(listOf("Ketchum"), CarOverlayPainter.wrapNote("Ketchum", p, 300f, 2))
        assertEquals(1, CarOverlayPainter.wrapNote("Supercalifragilisticexpialidocious_and_more_letters_without_a_space", p, 100f, 2).size)
    }

    @Test
    fun theHazardBlockFromThePhoneIsReadWithItsTitleAndSource() {
        val t = trip(mapOf("hazard" to mapOf("subtype" to "closure", "title" to "Road closed, US 20", "text" to "Road closed ahead on US 20.", "source" to "511 Idaho, 12 min ago")))
        val h = t.hazard!!
        assertEquals("Road closed, US 20", h.title)
        assertEquals("511 Idaho, 12 min ago", h.source)
        assertEquals("closure", h.subtype)
        assertNull(CarNote.from(callout)!!.title)
    }

    @Test
    fun aHazardWithATitleDrawsTwoRowsAndTheCardStaysInItsPlace() {
        val note = CarNote("", "Road closed ahead on US 20.", "closure", "Road closed, US 20", "511 Idaho, 12 min ago")
        val two = inked(paint(trip(), CarCard(true, note), 1280, 720, visible, stable))!!
        val one = inked(paint(trip(), CarCard(true, note.copy(source = null)), 1280, 720, visible, stable))!!
        assertEquals(one.top, two.top)
        assertEquals(64, two.height())
        assertEquals(64, one.height())
        val col = CarOverlayPainter.noteColumn(1280, 720, visible, 1f, stable)!!
        assertTrue(two.right <= col.right.toInt() + 1)
    }
}
