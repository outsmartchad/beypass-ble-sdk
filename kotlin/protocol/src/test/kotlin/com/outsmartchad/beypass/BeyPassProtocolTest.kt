package com.outsmartchad.beypass

import kotlin.math.abs
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class BeyPassProtocolTest {

    private fun bytesOf(vararg values: Int): ByteArray =
        ByteArray(values.size) { values[it].toByte() }

    @Test
    fun attachDetachAndBatteryADCCalibration() {
        val attachedPacket = bytesOf(0xA0, 0x00, 0x00, 0x14, 0xC9, 0x00, 0x00, 0x00, 0x00, 0x00)
        val ev1 = assertNotNull(BeyPassProtocol.parseAttachDetach(attachedPacket))
        assertTrue(ev1.isAttached)
        assertEquals(0xC9, ev1.rawBatteryADC)
        assertEquals(3216, ev1.batteryMilliVolts)
        assertEquals(86, ev1.batteryPercent)

        val detachedPacket = bytesOf(0xA0, 0x00, 0x00, 0x10, 0xC1, 0x00, 0x00, 0x00, 0x00, 0x00)
        val ev2 = assertNotNull(BeyPassProtocol.parseAttachDetach(detachedPacket))
        assertFalse(ev2.isAttached)
        assertEquals(3088, ev2.batteryMilliVolts)
        assertEquals(77, ev2.batteryPercent)
        assertTrue(BeyPassProtocol.isReleaseTransition(ev1.rawStateByte, ev2.rawStateByte))
        assertFalse(BeyPassProtocol.isReleaseTransition(ev2.rawStateByte, ev1.rawStateByte))
    }

    @Test
    fun batteryADCOutOfEnvelopeReturnsNull() {
        val packet = bytesOf(0xA0, 0x00, 0x00, 0x04, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00)
        val ev = assertNotNull(BeyPassProtocol.parseAttachDetach(packet))
        assertNull(ev.batteryMilliVolts)
        assertNull(ev.batteryPercent)
    }

    @Test
    fun velocityProfileDecodingReciprocalPeriodMath() {
        fun makePacket(header: Int, channels: List<Int>): ByteArray {
            val out = ByteArray(17)
            out[0] = header.toByte()
            for (i in 0 until minOf(channels.size, 8)) {
                val v = channels[i]
                out[1 + i * 2] = (v and 0xFF).toByte()
                out[2 + i * 2] = ((v ushr 8) and 0xFF).toByte()
            }
            return out
        }

        val packets = mapOf(
            0x70 to makePacket(0x70, listOf(1250, 750, 625, 800, 1000, 1500, 0, 0)),
            0x71 to makePacket(0x71, emptyList()),
            0x72 to makePacket(0x72, emptyList()),
            0x73 to makePacket(0x73, emptyList()),
        )

        val profile = assertNotNull(BeyPassProtocol.parseProfile(packets))
        assertEquals(listOf(6000, 10000, 12000, 9375, 7500, 5000), profile.speeds)
        assertEquals(6000, profile.initialRPM)
        assertEquals(12000, profile.peakRPM)
        assertEquals(5000, profile.finalRPM)
        assertTrue(abs(profile.points[0].elapsedMs - 10.0) < 0.001)
        assertTrue(abs(profile.points[1].elapsedMs - 16.0) < 0.001)
        assertTrue(abs(profile.points[2].elapsedMs - 21.0) < 0.001)
        assertTrue(profile.stabilityRatio in 0.65..0.75)

        val truncated = packets.toMutableMap().apply { remove(0x73) }
        assertNull(BeyPassProtocol.parseProfile(truncated))
    }

    @Test
    fun snapshotRingAssemblySlotBoundaryAndCompletenessGate() {
        val packets = HashMap<Int, ByteArray>()
        for (h in 0xB0..0xB6) {
            val b = ByteArray(17)
            b[0] = h.toByte()
            packets[h] = b
        }

        val expectedSPs = listOf(7800, 8150, 9200, 10450, 8800, 9950, 11200, 10100, 12350)
        for ((idx, sp) in expectedSPs.withIndex()) {
            val k = idx + 1
            val h = ((k - 1) ushr 3) + 0xB0
            val off = ((k - 1) and 7) * 2 + 1
            packets[h]!![off] = (sp and 0xFF).toByte()
            packets[h]!![off + 1] = ((sp ushr 8) and 0xFF).toByte()
        }

        val b6 = packets[0xB6]!!
        b6[7] = (12350 and 0xFF).toByte()
        b6[8] = ((12350 ushr 8) and 0xFF).toByte()
        b6[9] = (42 and 0xFF).toByte()
        b6[10] = 0
        b6[11] = (expectedSPs.size and 0xFF).toByte()
        b6[12] = 0

        var sum = 0
        for (h in 0xB0..0xB6) {
            val p = packets[h]!!
            for (i in 1 until 17) sum += p[i].toInt() and 0xFF
        }
        val b7 = ByteArray(17)
        b7[0] = 0xB7.toByte()
        b7[16] = (sum and 0xFF).toByte()
        packets[0xB7] = b7

        val snapshot = assertNotNull(BeyPassProtocol.parseSnapshot(packets))
        assertEquals(12350, snapshot.maxSP)
        assertEquals(42, snapshot.shootCount)
        assertEquals(12350, snapshot.latestSP)
        assertEquals(expectedSPs, snapshot.launches.map { it.sp })
        assertTrue(snapshot.checksumMatched)

        val partial = packets.toMutableMap().apply { remove(0xB1) }
        assertNull(BeyPassProtocol.parseSnapshot(partial))
    }

    @Test
    fun headerBatteryProbeAdoptsUniqueStableVoltage() {
        val probe = BeyPassHeaderBatteryProbe()
        val samples = listOf(3120, 3115, 3110, 3118, 3105)
        var pct: Int? = null
        for ((i, mv) in samples.withIndex()) {
            val reply = ByteArray(10)
            reply[0] = 0x51
            reply[3] = (mv and 0xFF).toByte()
            reply[4] = ((mv ushr 8) and 0xFF).toByte()
            pct = probe.ingest(reply)
            if (i < 4) assertNull(pct)
        }
        assertEquals(3, probe.adoptedOffset)
        assertEquals(BeyPassProtocol.batteryPercent(3105), pct)
    }
}
