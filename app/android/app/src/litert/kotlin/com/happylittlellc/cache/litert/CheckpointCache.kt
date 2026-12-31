package com.happylittlellc.cache.litert

/**
 * The prompt checkpoints of the LiteRT bridge, as plain Kotlin so the choice rules run in JVM unit tests (no engine, no Android).
 * [T] is whatever holds the engine state for a text (the bridge uses a LiteRT Session); this class never calls into it, it only
 * hands it to [onEvict] when it leaves the cache.
 *
 * Rules:
 * - An entry is (text, sampler key, handle). It can be reused only by a prompt head that starts with its text and has the same
 *   sampler key (the sampler is part of a session's state).
 * - [best] returns the longest such entry.
 * - At most [maxEntries] are kept; the least recently used one is evicted first. There is no pinned entry: a warm prefix takes
 *   a slot like any other and is replaced by later heads.
 * - Offsets are UTF-16 String indexes (Kotlin String lengths), as on the channel.
 */
class CheckpointCache<T>(private val maxEntries: Int = 2, private val onEvict: (T) -> Unit) {
    /** [warm]: the entry was put by a warm (only for the label in events and logs). */
    class Entry<T>(val text: String, val sampler: String, val handle: T, val tokens: Int?, val warm: Boolean) {
        internal var lastUsed: Long = 0
    }

    private val entries = ArrayList<Entry<T>>()
    private var clock = 0L

    /** Entries held. */
    val size: Int get() = entries.size

    /** The texts held, for logs and tests. */
    fun texts(): List<String> = entries.map { it.text }

    /** The longest entry of this sampler whose text starts [head]; null when there is none. Marks it recently used. */
    fun best(sampler: String, head: String): Entry<T>? {
        var found: Entry<T>? = null
        for (e in entries) {
            if (e.sampler != sampler || e.text.length > head.length || !head.startsWith(e.text)) continue
            if (found == null || e.text.length > found.text.length) found = e
        }
        found?.lastUsed = ++clock
        return found
    }

    /**
     * An entry of this sampler that already holds [prefix] (its text is the prefix or extends it), or null. With [exact] (a new
     * chat, which has no use for another chat's checkpoint) only an entry whose text is the prefix counts.
     */
    fun covers(sampler: String, prefix: String, exact: Boolean = false): Entry<T>? =
        entries.firstOrNull { it.sampler == sampler && if (exact) it.text == prefix else it.text.startsWith(prefix) }

    /**
     * Keeps [handle]; evicts the least recently used entries beyond [maxEntries]. When an entry already holds the same text and
     * sampler, [handle] itself is evicted instead (the text is held once).
     */
    fun put(text: String, sampler: String, handle: T, tokens: Int? = null, warm: Boolean = false) {
        if (entries.any { it.sampler == sampler && it.text == text }) {
            onEvict(handle)
            return
        }
        entries.add(Entry(text, sampler, handle, tokens, warm).also { it.lastUsed = ++clock })
        while (entries.size > maxEntries) {
            val victim = entries.minByOrNull { it.lastUsed }!!
            entries.remove(victim)
            onEvict(victim.handle)
        }
    }

    /** Evicts everything. */
    fun clear() {
        val all = ArrayList(entries)
        entries.clear()
        for (e in all) onEvict(e.handle)
    }
}
