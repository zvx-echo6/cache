package com.happylittlellc.cache.litert

/**
 * Whether an engine error says the model's token limit was reached: the answer is then cut off (text already written), or the chat
 * is full (none yet). The iPhone bridge (LiteRtBridge.swift, isContextLimit) matches the same texts.
 */
internal fun isContextLimitMessage(message: String?): Boolean {
    val m = (message ?: "").lowercase()
    return m.contains("max_num_tokens") || m.contains("maxnumtokens") || m.contains("exceed") || m.contains("token limit") ||
        m.contains("max number of tokens") || m.contains("maximum kv-cache size")
}
