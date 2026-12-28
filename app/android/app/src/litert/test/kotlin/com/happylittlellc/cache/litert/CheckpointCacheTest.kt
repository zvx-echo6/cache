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
    fun evictsTheLeastRecentlyUsedUnpinnedEntry() {
        val c = cache(2)
        c.put("a", "s", "ha")
        c.put("b", "s", "hb")
        c.best("s", "a1")                 // a is now newer than b
        c.put("c", "s", "hc")
        assertEquals(listOf("hb"), evicted)
        assertEquals(setOf("a", "c"), c.texts().toSet())
    }

    @Test
    fun pinnedEntryIsNeverEvictedByUnpinnedOnes() {
        val c = cache(2)
        c.putPinned("sys", "s", "hp")
        for (i in 1..6) c.put("chat$i", "s", "h$i")
        assertTrue(c.texts().contains("sys"))
        assertEquals(3, c.size)
        assertTrue(!evicted.contains("hp"))
        assertTrue(c.best("s", "sys and more")!!.pinned)
    }

    @Test
    fun anUnpinnedEntryThatExtendsThePinnedOneWinsAndPinnedStillServesOthers() {
        val c = cache()
        c.putPinned("sys", "s", "hp")
        c.put("sys+q1", "s", "h1")
        assertEquals("h1", c.best("s", "sys+q1+q2")!!.handle)
        assertEquals("hp", c.best("s", "sys+other")!!.handle)
    }

    @Test
    fun aNewPinnedEntryReplacesAndEvictsTheOldOne() {
        val c = cache()
        c.putPinned("one", "s", "h1")
        c.putPinned("two", "s", "h2")
        assertEquals(listOf("h1"), evicted)
        assertEquals(listOf("two"), c.texts())
    }

    @Test
    fun pinningATextHeldUnpinnedHoldsItOnce() {
        val c = cache()
        c.put("sys", "s", "hu")
        c.putPinned("sys", "s", "hp")
        assertEquals(listOf("hu"), evicted)
        assertEquals(listOf("sys"), c.texts())
        assertTrue(c.best("s", "sys!")!!.pinned)
    }

    @Test
    fun aDuplicateUnpinnedPutEvictsTheNewHandle() {
        val c = cache()
        c.put("a", "s", "h1")
        c.put("a", "s", "h2")
        assertEquals(listOf("h2"), evicted)
        assertEquals(1, c.size)
        c.putPinned("p", "s", "hp")
        c.put("p", "s", "h3")
        assertEquals(listOf("h2", "h3"), evicted)
    }

    @Test
    fun coversNeedsTheExactTextAndSampler() {
        val c = cache()
        c.putPinned("sys", "s", "hp", tokens = 42)
        assertEquals(42, c.covers("s", "sys")!!.tokens)
        assertNull(c.covers("s", "sy"))
        assertNull(c.covers("s", "sys!"))
        assertNull(c.covers("t", "sys"))
    }

    @Test
    fun clearEvictsEverythingIncludingThePinnedEntry() {
        val c = cache()
        c.putPinned("p", "s", "hp")
        c.put("a", "s", "ha")
        c.put("b", "s", "hb")
        c.clear()
        assertEquals(0, c.size)
        assertEquals(setOf("hp", "ha", "hb"), evicted.toSet())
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
}
