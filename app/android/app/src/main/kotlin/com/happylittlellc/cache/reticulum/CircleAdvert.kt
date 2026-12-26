package com.happylittlellc.cache.reticulum

import java.nio.ByteBuffer
import java.util.UUID

/**
 * Group-only links (cache: group-only-links). What Kotlin does with circle codes: nothing but carry bytes.
 * Rust computes every code, builds the advert and decides which scan results to dial. Kotlin
 * - reads the advert Rust hands it ([CircleAdvert.parse]) and gives it to the platform advertiser,
 * - builds the platform scan filters from the fixed circle UUID prefix Rust gives it ([scanFilterSpecs]),
 * - passes the raw scan record of each result back to Rust ([recordBuffer]).
 */
internal class CircleAdvert(
    /** The primary circle UUID: the 128-bit service UUID of the main advert. */
    val uuid: UUID,
    /** Manufacturer data (without the company id) of the main advert: the version byte, then the second code if any. */
    val mainData: ByteArray,
    /** Manufacturer data (without the company id) of the scan response: the version byte, then up to six codes. */
    val scanResponseData: ByteArray,
    /**
     * The Nearby invite UUID (step 5), a service UUID of the scan response, present only while the Nearby page is open and
     * circles are set; then [scanResponseData] is the version-5 record (the Nearby marker). Null otherwise.
     */
    val scanUuid: UUID? = null,
) {
    companion object {
        /** The company id of the advert's manufacturer data. */
        const val COMPANY_ID = 0xFFFF

        /** The advert version byte of a group-only advert. */
        const val VERSION: Byte = 0x04

        /** The advert version byte of the Nearby advert (the Nearby marker follows). */
        const val NEARBY_VERSION: Byte = 0x05

        /** Room for the largest advert Rust writes: 16 + 1 + 5 + 1 + 25 bytes. */
        const val ADVERT_BUFFER = 64

        /** The circle UUID prefix is 12 bytes. */
        const val PREFIX_LEN = 12

        /** The most scan-record bytes passed to Rust; a legacy record is at most 62. */
        const val RECORD_MAX = 512

        /**
         * Reads the advert Rust wrote: `uuid (16, big-endian) | main_len | main data | scan_len | scan-response data`.
         * Null when [len] is 0 (nothing to advertise) or the layout is not exactly as described.
         */
        fun parse(blob: ByteArray, len: Int): CircleAdvert? {
            if (len < 18 || len > blob.size) return null
            val uuid = ByteBuffer.wrap(blob, 0, 16).let { UUID(it.long, it.long) }
            val mainLen = blob[16].toInt() and 0xff
            val scanLenAt = 17 + mainLen
            if (scanLenAt >= len) return null
            val scanLen = blob[scanLenAt].toInt() and 0xff
            val scanEnd = scanLenAt + 1 + scanLen
            // An optional trailing 16-byte UUID: the Nearby UUID of the scan response (step 5).
            val scanUuid = when (len - scanEnd) {
                0 -> null
                16 -> ByteBuffer.wrap(blob, scanEnd, 16).let { UUID(it.long, it.long) }
                else -> return null
            }
            return CircleAdvert(
                uuid,
                blob.copyOfRange(17, scanLenAt),
                blob.copyOfRange(scanLenAt + 1, scanEnd),
                scanUuid,
            )
        }

        /**
         * The scan filters, as plain data: a result passes if it matches any one. They replace the old filter on the public
         * Prns service UUID:
         * - manufacturer id 0xFFFF whose first data byte is 0x04 (the group-only version byte),
         * - manufacturer id 0xFFFF whose first data byte is 0x05 (the Nearby advert: Rust decides whether it is a Nearby sighting), and
         * - a 128-bit service UUID that starts with the Cache circle UUID prefix (the mask covers the first 12 bytes).
         */
        fun scanFilterSpecs(prefix: ByteArray): List<ScanFilterSpec> {
            val specs = mutableListOf(
                ScanFilterSpec(
                    manufacturerId = COMPANY_ID,
                    manufacturerData = byteArrayOf(VERSION),
                    manufacturerMask = byteArrayOf(0xFF.toByte()),
                ),
                ScanFilterSpec(
                    manufacturerId = COMPANY_ID,
                    manufacturerData = byteArrayOf(NEARBY_VERSION),
                    manufacturerMask = byteArrayOf(0xFF.toByte()),
                ),
            )
            if (prefix.size == PREFIX_LEN) {
                val padded = prefix + ByteArray(16 - PREFIX_LEN)
                val buffer = ByteBuffer.wrap(padded)
                val msb = buffer.long
                val lsb = buffer.long
                specs += ScanFilterSpec(
                    serviceUuid = UUID(msb, lsb),
                    serviceUuidMask = UUID(-1L, 0xFFFFFFFF00000000uL.toLong()),
                )
            }
            return specs
        }

        /** The raw scan record of a result as the direct buffer Rust reads, and how many bytes of it to read. */
        fun recordBuffer(record: ByteArray): ByteBuffer {
            val size = minOf(record.size, RECORD_MAX)
            val direct = ByteBuffer.allocateDirect(maxOf(size, 1))
            direct.put(record, 0, size)
            direct.position(0)
            direct.limit(size)
            return direct
        }
    }
}

/** One platform scan filter, as data (the platform class is only built in [BleLink]). */
internal class ScanFilterSpec(
    val serviceUuid: UUID? = null,
    val serviceUuidMask: UUID? = null,
    val manufacturerId: Int? = null,
    val manufacturerData: ByteArray? = null,
    val manufacturerMask: ByteArray? = null,
)
