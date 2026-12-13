package com.happylittlellc.cache.car

/**
 * The road notes the voice just said, as Dart sends them in the trip (lib/car/car_trip.dart): plain data, painted by
 * [CarOverlayPainter]. A [CarNote] is a scenery, town or speed-limit line (`callout`) or a hazard (`hazard`); a [CarSection]
 * is the chip for the hairpin or winding-road section the vehicle is in. Nothing here works anything out about the road.
 */
/** [title] and [source] are a hazard's kind-and-road line and its source and age (the hazard block); null for a callout. */
data class CarNote(val kind: String, val text: String, val subtype: String?, val title: String? = null, val source: String? = null) {
    companion object {
        /** Null for anything without words to show. */
        fun from(v: Any?): CarNote? {
            val m = v.asMap() ?: return null
            val text = (m["text"] as? String)?.trim().orEmpty()
            if (text.isEmpty()) return null
            return CarNote(
                kind = m["kind"] as? String ?: "",
                text = text,
                subtype = (m["subtype"] as? String)?.takeIf { it.isNotBlank() },
                title = (m["title"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
                source = (m["source"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
            )
        }
    }
}

/** The chip while in a hairpin or winding-road section: "Hairpins · 4 mi". [subtype] is the phone's word for the kind of section. */
data class CarSection(val subtype: String, val text: String) {
    companion object {
        fun from(v: Any?): CarSection? {
            val m = v.asMap() ?: return null
            val text = (m["text"] as? String)?.trim().orEmpty()
            if (text.isEmpty()) return null
            return CarSection(subtype = m["subtype"] as? String ?: "", text = text)
        }
    }
}

/** The card the car draws now: a hazard or a callout, with its words. */
data class CarCard(val hazard: Boolean, val note: CarNote)

/**
 * Which card shows, and for how long. The phone expires its own card after about ten seconds, but the trip is only pushed
 * when something changes, so the car keeps the time itself: a note is shown for [SHOWN_MS] from the moment the car first sees
 * it, and not again while the phone keeps sending the same one. A hazard outranks a callout: while a hazard is within its
 * time it is the card, and the callout is the card again only if it still has time left once the hazard is over. Pure sums on
 * a clock that is handed in: no View, no timer.
 */
class CarCardClock(private val shownMs: Long = SHOWN_MS) {
    private var callout: CarNote? = null
    private var calloutAt = 0L
    private var hazard: CarNote? = null
    private var hazardAt = 0L

    /** Takes what [trip] carries as of [now]. Nothing is kept while the trip is not guiding or has arrived. */
    fun update(trip: CarTrip, now: Long) {
        val live = trip.guiding && !trip.arrived
        val c = if (live) trip.callout else null
        val h = if (live) trip.hazard else null
        if (c != callout) {
            callout = c
            calloutAt = now
        }
        if (h != hazard) {
            hazard = h
            hazardAt = now
        }
    }

    /** The card at [now]: the hazard if its time is not over, else the callout if its time is not over, else none. */
    fun card(now: Long): CarCard? {
        val h = hazard
        if (h != null && now - hazardAt < shownMs) return CarCard(true, h)
        val c = callout
        if (c != null && now - calloutAt < shownMs) return CarCard(false, c)
        return null
    }

    /** How long from [now] until the card next changes by itself (a time running out), or null while nothing will. */
    fun nextIn(now: Long): Long? {
        val left = listOfNotNull(
            hazard?.let { hazardAt + shownMs - now },
            callout?.let { calloutAt + shownMs - now },
        ).filter { it > 0L }
        return left.minOrNull()
    }

    companion object {
        /** About ten seconds, as on the phone (kCardShown in lib/nav/voice_guidance/voice_scheduler.dart). */
        const val SHOWN_MS = 10_000L
    }
}
