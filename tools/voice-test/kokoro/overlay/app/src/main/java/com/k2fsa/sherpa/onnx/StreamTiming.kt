package com.k2fsa.sherpa.onnx

internal data class PcmChunk(val atNs: Long, val frames: Int)

internal data class PcmDelivery(
    val firstNs: Long,
    val firstSource: String,
    val kind: String,
    val callbackCount: Int,
    val callbackFrames: Long,
    val gapsNs: List<Long>,
) {
    companion object {
        fun measure(chunks: List<PcmChunk>, endNs: Long, frames: Int, rate: Int): PcmDelivery {
            val callbackFrames = chunks.sumOf { it.frames.toLong() }
            require(callbackFrames <= frames) { "Callback frames exceeded returned PCM frames" }
            if (chunks.isEmpty()) {
                return PcmDelivery(endNs, "return", "return_only", 0, 0, emptyList())
            }

            val first = chunks.first()
            // Start virtual playback at the first PCM. Earlier chunks can leave
            // surplus audio when a later chunk arrives before the buffer drains.
            var bufferedUntil = first.atNs
            val gaps = mutableListOf<Long>()
            fun deliver(chunk: PcmChunk) {
                if (chunk.atNs > bufferedUntil) gaps.add(chunk.atNs - bufferedUntil)
                bufferedUntil = maxOf(bufferedUntil, chunk.atNs) +
                    chunk.frames.toLong() * 1_000_000_000L / rate
            }
            chunks.forEach(::deliver)
            if (callbackFrames < frames) {
                deliver(PcmChunk(endNs, (frames - callbackFrames).toInt()))
            }
            val kind = when {
                callbackFrames < frames -> "callbacks_plus_return"
                chunks.size == 1 -> "whole_callback"
                else -> "multiple_callbacks"
            }
            return PcmDelivery(first.atNs, "callback", kind, chunks.size, callbackFrames, gaps)
        }
    }
}
