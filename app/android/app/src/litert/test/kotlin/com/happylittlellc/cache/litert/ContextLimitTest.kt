package com.happylittlellc.cache.litert

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ContextLimitTest {
    @Test
    fun aFullKvCacheIsAContextLimit() {
        assertTrue(isContextLimitMessage("Status Code: 13. Message: Maximum kv-cache size reached."))
    }

    @Test
    fun theOtherWordingsStillMatch() {
        for (m in listOf("max_num_tokens", "maxNumTokens reached", "input exceeds the limit", "Token limit", "Max number of tokens reached.")) {
            assertTrue(m, isContextLimitMessage(m))
        }
    }

    @Test
    fun otherErrorsDoNot() {
        assertFalse(isContextLimitMessage(null))
        assertFalse(isContextLimitMessage("Failed to invoke the compiled model"))
    }
}
