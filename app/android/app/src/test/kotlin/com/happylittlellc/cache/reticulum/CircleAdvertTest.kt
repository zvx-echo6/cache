package com.happylittlellc.cache.reticulum

import java.nio.ByteBuffer
import java.util.UUID
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Group-only links: the advert Rust hands Kotlin, the scan filters Kotlin builds, and the scan record Kotlin hands back. */
class CircleAdvertTest {
    /** The public Prns GATT service UUID, which is no longer advertised or scanned for. */
    private val prnsService: UUID = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e3")
    private val prefix =ByteArray(12) { (0xC0 + it).toByte() }

    private fun uuidBytes(code: ByteArray): ByteArray = prefix + code

    private fun uuidOf(bytes: ByteArray): UUID = ByteBuffer.wrap(bytes).let { UUID(it.long, it.long) }

    /** The blob in the layout Rust writes: uuid | main_len | main | scan_len | scan. */
    private fun blob(uuid: ByteArray, main: ByteArray, scan: ByteArray): ByteArray =
        uuid + byteArrayOf(main.size.toByte()) + main + byteArrayOf(scan.size.toByte()) + scan

    @Test
    fun theAdvertRustWritesIsReadBackFieldByField() {
        val primary = uuidBytes(byteArrayOf(1, 1, 1, 1))
        val main = byteArrayOf(4, 2, 2, 2, 2)
        val scan = byteArrayOf(4, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3)
        val bytes = blob(primary, main, scan)
        val advert = CircleAdvert.parse(bytes, bytes.size)
        assertNotNull(advert)
        assertEquals(uuidOf(primary), advert!!.uuid)
        assertArrayEquals(main, advert.mainData)
        assertArrayEquals(scan, advert.scanResponseData)
        // The manufacturer data both begin with the group-only version byte.
        assertEquals(CircleAdvert.VERSION, advert.mainData[0])
        assertEquals(CircleAdvert.VERSION, advert.scanResponseData[0])
    }

    @Test
    fun noAdvertOrABrokenOneMeansNothingToAdvertise() {
        val good = blob(uuidBytes(byteArrayOf(1, 1, 1, 1)), byteArrayOf(4), byteArrayOf(4, 1, 1, 1, 1))
        // Rust returns length 0 when there are no circles.
        assertNull(CircleAdvert.parse(ByteArray(CircleAdvert.ADVERT_BUFFER), 0))
        assertNotNull(CircleAdvert.parse(good, good.size))
        // A length that does not match the layout, or runs past the buffer, is refused.
        assertNull(CircleAdvert.parse(good, good.size - 1))
        assertNull(CircleAdvert.parse(good, good.size + 1))
        val liar = good.copyOf().also { it[16] = 100 }
        assertNull(CircleAdvert.parse(liar, liar.size))
    }

    @Test
    fun theScanFiltersMatchTheVersionFourManufacturerDataAndTheCircleUuidPrefix() {
        val specs = CircleAdvert.scanFilterSpecs(prefix)
        assertEquals(2, specs.size)
        val manufacturer = specs.single { it.manufacturerId != null }
        assertEquals(0xFFFF, manufacturer.manufacturerId)
        assertArrayEquals(byteArrayOf(0x04), manufacturer.manufacturerData)
        assertArrayEquals(byteArrayOf(0xFF.toByte()), manufacturer.manufacturerMask)
        val uuid = specs.single { it.serviceUuid != null }
        // A circle UUID (any code) passes the masked comparison; the public Prns service UUID does not.
        val mask = uuid.serviceUuidMask!!
        fun masked(value: UUID): Pair<Long, Long> =
            Pair(value.mostSignificantBits and mask.mostSignificantBits, value.leastSignificantBits and mask.leastSignificantBits)
        fun passes(candidate: UUID): Boolean = masked(candidate) == masked(uuid.serviceUuid!!)
        assertTrue(passes(uuidOf(uuidBytes(byteArrayOf(1, 2, 3, 4)))))
        assertTrue(passes(uuidOf(uuidBytes(byteArrayOf(-1, -1, -1, -1)))))
        assertFalse(passes(prnsService))
        val otherPrefix = prefix.copyOf().also { it[11] = (it[11] + 1).toByte() }
        assertFalse(passes(uuidOf(otherPrefix + byteArrayOf(1, 2, 3, 4))))
        // No filter names the public Prns service UUID.
        assertTrue(specs.none { it.serviceUuid == prnsService })
    }

    @Test
    fun withoutAPrefixOnlyTheManufacturerFilterIsBuilt() {
        val specs = CircleAdvert.scanFilterSpecs(ByteArray(0))
        assertEquals(1, specs.size)
        assertEquals(0xFFFF, specs[0].manufacturerId)
    }

    @Test
    fun theScanRecordGoesToRustByteForByteAndIsCapped() {
        val record = ByteArray(62) { it.toByte() }
        val buffer = CircleAdvert.recordBuffer(record)
        assertTrue(buffer.isDirect)
        assertEquals(62, buffer.remaining())
        val read = ByteArray(62)
        buffer.get(read)
        assertArrayEquals(record, read)
        assertEquals(CircleAdvert.RECORD_MAX, CircleAdvert.recordBuffer(ByteArray(2_000)).remaining())
    }
}
