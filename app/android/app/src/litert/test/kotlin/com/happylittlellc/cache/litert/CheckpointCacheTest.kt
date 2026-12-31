package com.happylittlellc.cache.litert

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CheckpointCacheTest {
    private val evicted = ArrayList<String>()
    private fun cache(max: Int = 2) = CheckpointCache<String>(max) { evicted.add(it) }

    @Test
    fun emptyCacheHasNoMatch() {
        val c = cache()
        assertNull(c.best("s", "anything"))
        assertEquals(0, c.size)
    }

    @Test
    fun picksTheLongestPrefix() {
        val c = cache(3)
        c.put("ab", "s", "h-ab")
        c.put("abcd", "s", "h-abcd")
        c.put("abx", "s", "h-abx")
        assertEquals("h-abcd", c.best("s", "abcdef")!!.handle)
        assertEquals("h-abx", c.best("s", "abxyz")!!.handle)
        assertEquals("h-ab", c.best("s", "abq")!!.handle)
        assertNull(c.best("s", "a"))
        assertNull(c.best("s", "zzz"))
    }

    @Test
    fun entryEqualToTheHeadMatches() {
        val c = cache()
        c.put("abc", "s", "h")
        assertEquals("h", c.best("s", "abc")!!.handle)
    }

    @Test
    fun otherSamplerNeverMatches() {
        val c = cache()
        c.put("abc", "0.0", "h")
        assertNull(c.best("default", "abcdef"))
        assertNotNull(c.best("0.0", "abcdef"))
    }

    @Test
    fun evictsTheLeastRecentlyUsedEntry() {
        val c = cache(2)
        c.put("a", "s", "ha")
        c.put("b", "s", "hb")
        c.best("s", "a1")                 // a is now newer than b
        c.put("c", "s", "hc")
        assertEquals(listOf("hb"), evicted)
        assertEquals(setOf("a", "c"), c.texts().toSet())
    }

    @Test
    fun aHeadPutAfterTheWarmPrefixLeavesOnlyTheHead() {
        val c = cache(1)
        c.put("sys", "s", "hw", warm = true)
        assertTrue(c.best("s", "sys+q1")!!.warm)
        c.put("sys+q1", "s", "h1")
        assertEquals(listOf("sys+q1"), c.texts())
        assertEquals(listOf("hw"), evicted)
        assertTrue(!c.best("s", "sys+q1+q2")!!.warm)
        assertNull(c.best("s", "sys+other"))
    }

    @Test
    fun aWarmPutReplacesAnUnrelatedEntry() {
        val c = cache(1)
        c.put("old chat", "s", "h1")
        assertNull(c.covers("s", "sys"))
        c.put("sys", "s", "hw", warm = true)
        assertEquals(listOf("sys"), c.texts())
        assertEquals(listOf("h1"), evicted)
    }

    @Test
    fun aDuplicatePutEvictsTheNewHandle() {
        val c = cache()
        c.put("a", "s", "h1")
        c.put("a", "s", "h2")
        assertEquals(listOf("h2"), evicted)
        assertEquals(1, c.size)
    }

    @Test
    fun coversNeedsThePrefixAndSampler() {
        val c = cache()
        c.put("sys", "s", "hw", tokens = 42, warm = true)
        assertEquals(42, c.covers("s", "sys")!!.tokens)
        assertNotNull(c.covers("s", "sy"))
        assertNull(c.covers("s", "sys!"))
        assertNull(c.covers("t", "sys"))
    }

    @Test
    fun aNewChatsWarmDoesNotCountAnExtendingEntryAndReplacesIt() {
        val c = cache(1)
        c.put("sys+old chat", "s", "h1")
        assertNotNull(c.covers("s", "sys"))
        assertNull(c.covers("s", "sys", exact = true))
        c.put("sys", "s", "hw", warm = true)
        assertEquals(listOf("sys"), c.texts())
        assertEquals(listOf("h1"), evicted)
        assertNotNull(c.covers("s", "sys", exact = true))
    }

    @Test
    fun clearEvictsEverything() {
        val c = cache()
        c.put("p", "s", "hp", warm = true)
        c.put("a", "s", "ha")
        c.clear()
        assertEquals(0, c.size)
        assertEquals(setOf("hp", "ha"), evicted.toSet())
        assertNull(c.best("s", "p a b"))
    }

    @Test
    fun offsetsAreUtf16Indexes() {
        val c = cache()
        val text = "a\uD83D\uDE00" // a, then a 2-unit character
        c.put(text, "s", "h")
        assertEquals(3, text.length)
        assertEquals("h", c.best("s", text + "tail")!!.handle)
        assertNull(c.best("s", "a\uD83D"))
    }

    @Test
    fun aReadOfTheCompactedHistoryReplacesTheChatCheckpointInTheOneSlot() {
        val c = cache(1)
        c.put("sys old-history q1", "s", "h-head", tokens = 30)
        // The bridge's warm with chat set: the compacted history, kept as a chat entry (warm = false).
        c.put("sys stub-history ", "s", "h-compacted", tokens = 20, warm = false)
        assertEquals(listOf("sys stub-history "), c.texts())
        assertEquals(listOf("h-head"), evicted)
        val next = c.best("s", "sys stub-history q2")!!
        assertEquals("h-compacted", next.handle)
        assertEquals(false, next.warm)
    }
}
