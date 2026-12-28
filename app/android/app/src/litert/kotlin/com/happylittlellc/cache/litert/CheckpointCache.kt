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
 * - One entry is pinned (the warm prefix). It is never evicted to make room; only a newer pinned entry replaces it, or [clear].
 * - The others are kept in at most [maxUnpinned] slots; the least recently used one is evicted first.
 * - Offsets are UTF-16 String indexes (Kotlin String lengths), as on the channel.
 */
class CheckpointCache<T>(private val maxUnpinned: Int = 2, private val onEvict: (T) -> Unit) {
    class Entry<T>(val text: String, val sampler: String, val handle: T, val pinned: Boolean, val tokens: Int?) {
        internal var lastUsed: Long = 0
    }

    private var pinned: Entry<T>? = null
    private val others = ArrayList<Entry<T>>()
    private var clock = 0L

    /** Entries held, the pinned one included. */
    val size: Int get() = others.size + (if (pinned != null) 1 else 0)

    /** The texts held (pinned first), for logs and tests. */
    fun texts(): List<String> = listOfNotNull(pinned?.text) + others.map { it.text }

    /** The longest entry of this sampler whose text starts [head]; null when there is none. Marks it recently used. */
    fun best(sampler: String, head: String): Entry<T>? {
        var found: Entry<T>? = null
        for (e in candidates()) {
            if (e.sampler != sampler || e.text.length > head.length || !head.startsWith(e.text)) continue
            if (found == null || e.text.length > found.text.length) found = e
        }
        found?.lastUsed = ++clock
        return found
    }

    /** The entry of this sampler that holds exactly [prefix] (a request starting with it needs no prefill of it), or null. */
    fun covers(sampler: String, prefix: String): Entry<T>? = candidates().firstOrNull { it.sampler == sampler && it.text == prefix }

    /**
     * Keeps [handle] as the pinned entry, replacing (and evicting) the previous pinned one. An unpinned entry with the same
     * text and sampler is evicted too, so the text is held once.
     */
    fun putPinned(text: String, sampler: String, handle: T, tokens: Int? = null) {
        val old = pinned
        val dupe = others.firstOrNull { it.sampler == sampler && it.text == text }
        if (dupe != null) {
            others.remove(dupe)
            onEvict(dupe.handle)
        }
        pinned = Entry(text, sampler, handle, true, tokens).also { it.lastUsed = ++clock }
        if (old != null) onEvict(old.handle)
    }

    /**
     * Keeps [handle] as an unpinned entry; evicts the least recently used unpinned ones beyond [maxUnpinned]. When the pinned or
     * an unpinned entry already holds the same text and sampler, [handle] itself is evicted instead (the text is held once).
     */
    fun put(text: String, sampler: String, handle: T, tokens: Int? = null) {
        if (candidates().any { it.sampler == sampler && it.text == text }) {
            onEvict(handle)
            return
        }
        others.add(Entry(text, sampler, handle, false, tokens).also { it.lastUsed = ++clock })
        while (others.size > maxUnpinned) {
            val victim = others.minByOrNull { it.lastUsed }!!
            others.remove(victim)
            onEvict(victim.handle)
        }
    }

    /** Evicts everything, the pinned entry included. */
    fun clear() {
        val all = ArrayList<Entry<T>>()
        pinned?.let { all.add(it) }
        all.addAll(others)
        pinned = null
        others.clear()
        for (e in all) onEvict(e.handle)
    }

    private fun candidates(): List<Entry<T>> = listOfNotNull(pinned) + others
}
