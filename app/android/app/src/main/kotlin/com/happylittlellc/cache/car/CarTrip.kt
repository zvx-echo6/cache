package com.happylittlellc.cache.car

/**
 * The trip as Dart pushed it (lib/car/car_trip.dart): the phone's guidance, read only. Numbers are meters and seconds; the
 * turn is the phone's TurnIcon name.
 */
data class CarStep(
    val turn: String,
    val type: String,
    val cue: String,
    val road: String?,
    val distanceM: Double,
    /** The cue in the words that fit, longest first, with the cue as it is without a landmark last; empty: just [cue]. */
    val cueVariants: List<String> = emptyList(),
)

/** A stop still ahead on the route (the phone's Add stop, or the car's). [number] is the one the turn card says when the stop
 * is reached: its place in the route as it was made, kept when the stops before it are passed. [lat] and [lon]: where it is
 * (its row shows it on the map); null from a phone that does not send them. */
data class CarStop(val name: String, val address: String?, val number: Int, val lat: Double? = null, val lon: Double? = null)

data class CarRoute(val index: Int, val distanceM: Double, val durationS: Long, val via: String?)

/** The phone's ready offer. expiresAt is Unix time in milliseconds. */
data class CarRouteChoice(
    val token: String,
    val revision: Long,
    val road: String,
    val reason: String,
    val deltaS: Long,
    val kind: String,
    val expiresAt: Long,
    val alertTitle: String,
    val alertSubtitle: String,
    val acceptLabel: String,
) {
    companion object {
        fun from(value: Any?): CarRouteChoice? {
            val m = value.asMap() ?: return null
            fun text(key: String) = (m[key] as? String)?.takeIf { it.isNotBlank() }
            fun integer(key: String): Long? = when (val n = m[key]) {
                is Int -> n.toLong()
                is Long -> n
                else -> null
            }
            val kind = text("kind") ?: return null
            if (kind != "faster" && kind != "closure") return null
            return CarRouteChoice(
                token = text("token") ?: return null,
                revision = integer("revision")?.takeIf { it >= 0 } ?: return null,
                road = text("road") ?: return null,
                reason = text("reason") ?: return null,
                deltaS = integer("deltaS") ?: return null,
                kind = kind,
                expiresAt = integer("expiresAt")?.takeIf { it > 0 } ?: return null,
                alertTitle = text("alertTitle") ?: return null,
                alertSubtitle = text("alertSubtitle") ?: return null,
                acceptLabel = text("acceptLabel") ?: return null,
            )
        }
    }
}

data class CarTrip(
    val phase: String,
    val available: Boolean,
    val imperial: Boolean,
    val routing: Boolean,
    val error: String?,
    val destinationName: String?,
    val destinationAddress: String?,
    val destinationLat: Double?,
    val destinationLon: Double?,
    val routes: List<CarRoute>,
    val routeIndex: Int,
    val routeId: String?,
    val voiceOn: Boolean,
    val arrived: Boolean,
    val rerouting: Boolean,
    val lat: Double?,
    val lon: Double?,
    val heading: Double?,
    val step: CarStep?,
    val then: CarStep?,
    val currentRoad: String?,
    val remainingM: Double?,
    val remainingS: Long?,
    val etaMs: Long?,
    val overlay: CarOverlaySwitches = CarOverlaySwitches.DEFAULT,
    val climb: CarClimb? = null,
    val overview: CarOverview? = null,
    val palette: CarOverlayColors? = null,
    val stops: List<CarStop> = emptyList(),
    /** The road notes the voice just said (CarRoadNotes.kt): a scenery, town or speed-limit card, a hazard card, and the chip while in a winding-road section. */
    val callout: CarNote? = null,
    val hazard: CarNote? = null,
    val section: CarSection? = null,
    val routeChoice: CarRouteChoice? = null,
) {
    val guiding: Boolean get() = phase == "guiding"
    val previewing: Boolean get() = phase == "previewing"

    /**
     * This trip with guidance over, as the phone pushes it once its own guidance has ended (lib/car/car_trip.dart): back to
     * browsing with no routes, step, estimate, climb or overview. The car side uses it to say so at once, before the phone has
     * answered ([CarLink.stopGuidance]).
     */
    fun ended(): CarTrip = copy(
        phase = "browsing", routing = false, error = null, routes = emptyList(), routeIndex = 0, routeId = null, arrived = false,
        rerouting = false, step = null, then = null, currentRoad = null, remainingM = null, remainingS = null, etaMs = null,
        climb = null, overview = null, stops = emptyList(), callout = null, hazard = null, section = null, routeChoice = null,
    )

    companion object {
        val EMPTY = CarTrip(
            phase = "browsing", available = false, imperial = false, routing = false, error = null, destinationName = null,
            destinationAddress = null, destinationLat = null, destinationLon = null, routes = emptyList(), routeIndex = 0,
            routeId = null, voiceOn = true, arrived = false, rerouting = false, lat = null, lon = null, heading = null, step = null,
            then = null, currentRoad = null, remainingM = null, remainingS = null, etaMs = null,
        )

        fun from(m: Map<String, Any?>): CarTrip {
            val dest = m["destination"].asMap()
            val pos = m["position"].asMap()
            return CarTrip(
                phase = m["phase"] as? String ?: "browsing",
                available = m["available"] == true,
                imperial = m["units"] == "imperial",
                routing = m["routing"] == true,
                error = m["error"] as? String,
                destinationName = dest?.get("name") as? String,
                destinationAddress = (dest?.get("address") as? String)?.takeIf { it.isNotBlank() },
                destinationLat = dest?.get("lat").asDouble(),
                destinationLon = dest?.get("lon").asDouble(),
                routes = (m["routes"] as? List<*>).orEmpty().mapNotNull { r ->
                    val x = r.asMap() ?: return@mapNotNull null
                    CarRoute(
                        index = (x["index"] as? Number)?.toInt() ?: 0,
                        distanceM = x["distanceM"].asDouble() ?: 0.0,
                        durationS = (x["durationS"] as? Number)?.toLong() ?: 0L,
                        via = x["via"] as? String,
                    )
                },
                routeIndex = (m["routeIndex"] as? Number)?.toInt() ?: 0,
                routeId = m["routeId"] as? String,
                voiceOn = m["voiceOn"] != false,
                arrived = m["arrived"] == true,
                rerouting = m["rerouting"] == true,
                lat = pos?.get("lat").asDouble(),
                lon = pos?.get("lon").asDouble(),
                heading = pos?.get("heading").asDouble(),
                step = step(m["step"]),
                then = step(m["then"]),
                currentRoad = m["currentRoad"] as? String,
                remainingM = m["remainingM"].asDouble(),
                remainingS = (m["remainingS"] as? Number)?.toLong(),
                etaMs = (m["etaMs"] as? Number)?.toLong(),
                overlay = CarOverlaySwitches.from(m["overlay"]),
                climb = CarClimb.from(m["climb"]),
                overview = CarOverview.from(m["overview"]),
                palette = CarOverlayColors.from(m["palette"]),
                callout = CarNote.from(m["callout"]),
                hazard = CarNote.from(m["hazard"]),
                section = CarSection.from(m["section"]),
                routeChoice = if (m["phase"] == "guiding" && m["arrived"] != true && m["rerouting"] != true) {
                    CarRouteChoice.from(m["routeChoice"])
                } else null,
                stops = (m["stops"] as? List<*>).orEmpty().mapIndexedNotNull { i, s ->
                    val x = s.asMap() ?: return@mapIndexedNotNull null
                    CarStop(
                        name = x["name"] as? String ?: return@mapIndexedNotNull null,
                        address = (x["address"] as? String)?.takeIf { it.isNotBlank() },
                        number = (x["number"] as? Number)?.toInt() ?: (i + 1),
                        lat = (x["lat"] as? Number)?.toDouble(),
                        lon = (x["lon"] as? Number)?.toDouble(),
                    )
                },
            )
        }

        private fun step(v: Any?): CarStep? {
            val s = v.asMap() ?: return null
            return CarStep(
                turn = s["turn"] as? String ?: "straight",
                type = s["type"] as? String ?: "",
                cue = s["cue"] as? String ?: "",
                road = (s["road"] as? String)?.takeIf { it.isNotBlank() },
                distanceM = s["distanceM"].asDouble() ?: 0.0,
                cueVariants = (s["cueVariants"] as? List<*>)?.filterIsInstance<String>()?.filter { it.isNotBlank() } ?: emptyList(),
            )
        }
    }
}

/** A place the car can go to, as Dart lists them (saved places, search results). */
data class CarPlace(val id: String, val name: String, val address: String?, val lat: Double, val lon: Double, val distanceM: Double?) {
    companion object {
        fun from(v: Any?): CarPlace? {
            val m = v.asMap() ?: return null
            val id = m["id"] as? String ?: return null
            return CarPlace(
                id = id,
                name = m["name"] as? String ?: "",
                address = (m["address"] as? String)?.takeIf { it.isNotBlank() },
                lat = m["lat"].asDouble() ?: return null,
                lon = m["lon"].asDouble() ?: return null,
                distanceM = m["distanceM"].asDouble(),
            )
        }

        fun list(v: Any?): List<CarPlace> = (v as? List<*>).orEmpty().mapNotNull { from(it) }
    }
}

@Suppress("UNCHECKED_CAST")
internal fun Any?.asMap(): Map<String, Any?>? = this as? Map<String, Any?>

internal fun Any?.asDouble(): Double? = (this as? Number)?.toDouble()
