package com.outsmartchad.beypass

import java.util.UUID

/**
 * Protocol constants for the Takara Tomy BeyBattle Pass (BX-09, advertised as `BEYBLADE_TOOL01`).
 */
object BeyPassConstants {
    const val DEVICE_NAME = "BEYBLADE_TOOL01"

    val MAIN_SERVICE_UUID: UUID = UUID.fromString("55c40000-f8eb-11ec-b939-0242ac120002")
    val BATTERY_SERVICE_UUID: UUID = UUID.fromString("0000180f-0000-1000-8000-00805f9b34fb")
    val BATTERY_CHARACTERISTIC_UUID: UUID = UUID.fromString("00002a19-0000-1000-8000-00805f9b34fb")
    val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

    // Outbound single-byte commands
    const val CMD_GET_HEADER = 0x51
    const val CMD_GET_DATA = 0x74
    const val CMD_CLEAR = 0x75

    // Inbound notification tag bytes (byte 0)
    const val HDR_ATTACH_DETACH = 0xA0
    const val HDR_LIST_FIRST = 0xB0
    const val HDR_LIST_LAST = 0xB6
    const val HDR_CHECKSUM = 0xB7
    const val HDR_PROFILE_FIRST = 0x70
    const val HDR_PROFILE_LAST = 0x73

    /** Each profile channel counts 8µs sensor ticks per rotation: `7_500_000 / nRefs` [RPM]. */
    const val PROFILE_RPM_NUMERATOR = 7_500_000

    /** `nRefs * 8µs` expressed in milliseconds: `nRefs / 125.0`. */
    const val PROFILE_TICKS_PER_MS = 125.0

    /** Maximum plausible Shoot Power reading reported by the Pass. */
    const val MAX_VALID_SP = 32_767

    /** Hardware ring-buffer capacity on the Pass. */
    const val MAX_RING_SLOTS = 50
}

/** One launch stored in the Pass's 50-slot ring buffer (`index` is 1-based, oldest -> newest). */
data class BeyPassLaunch(
    val index: Int,
    val sp: Int,
)

/** Full snapshot assembled from `0xB0..0xB7` packets returned by `GET_DATA` (`0x74`). */
data class BeyPassSnapshot(
    val maxSP: Int,
    val shootCount: Int,
    val launches: List<BeyPassLaunch>,
    val checksumMatched: Boolean = true,
) {
    val latestSP: Int get() = launches.lastOrNull()?.sp ?: 0
}

/** One discrete rotation sample along the launch velocity curve (`0x70..0x73`). */
data class BeyPassProfilePoint(
    val ticks: Int,
    val rpm: Int,
    val elapsedMs: Double,
)

/** Complete decoded velocity curve for the most recent launch. */
data class BeyPassLaunchProfile(
    val points: List<BeyPassProfilePoint>,
) {
    val speeds: List<Int> get() = points.map { it.rpm }
    val elapsedTimesMs: List<Double> get() = points.map { it.elapsedMs }
    val initialRPM: Int get() = points.firstOrNull()?.rpm ?: 0
    val peakRPM: Int get() = points.maxOfOrNull { it.rpm } ?: 0
    val finalRPM: Int get() = points.lastOrNull()?.rpm ?: 0
    val totalDurationMs: Double get() = points.lastOrNull()?.elapsedMs ?: 0.0

    /** Peak-to-mean consistency ratio in 0.0..1.0. */
    val stabilityRatio: Double
        get() {
            if (points.isEmpty() || peakRPM <= 0) return 0.0
            val mean = points.sumOf { it.rpm }.toDouble() / points.size
            return (mean / peakRPM.toDouble()).coerceIn(0.0, 1.0)
        }
}

/** Decoded `0xA0` attach/detach + live battery ADC telemetry notification. */
data class BeyPassAttachEvent(
    val rawStateByte: Int,
    val isAttached: Boolean,
    val rawBatteryADC: Int,
    val batteryMilliVolts: Int?,
    val batteryPercent: Int?,
)

/**
 * Pure, platform-agnostic packet decoder for the Takara Tomy BeyBattle Pass BLE protocol.
 *
 * Byte-for-byte parity with the Swift `BeyPassProtocol` implementation so iOS and Android
 * produce identical launch snapshots, RPM curves, and battery percentages from identical bytes.
 */
object BeyPassProtocol {
    /** Valid 8-bit ADC envelope at `0xA0` offset 4 (`106 * 16 = 1696 mV` .. `212 * 16 = 3392 mV`). */
    val A0_BATTERY_ADC_RANGE: IntRange = 106..212

    /** Read an unsigned 16-bit little-endian integer at [offset]. */
    fun u16le(bytes: ByteArray, offset: Int): Int {
        if (offset < 0 || offset + 1 >= bytes.size) return 0
        return ((bytes[offset + 1].toInt() and 0xFF) shl 8) or (bytes[offset].toInt() and 0xFF)
    }

    /**
     * Map 2xAAA alkaline pack voltage (2.00 V - 3.40 V) to 0..100%.
     *
     * Two-point calibrated on hardware:
     * - `0xC9` (`201 * 16 = 3216 mV`) -> `86%`
     * - `0xC1` (`193 * 16 = 3088 mV`) -> `77%`
     */
    fun batteryPercent(milliVolts: Int): Int =
        ((milliVolts - 2000) * 100 / 1400).coerceIn(0, 100)

    /** Parse a `0xA0` attach/detach + battery telemetry notification. */
    fun parseAttachDetach(bytes: ByteArray): BeyPassAttachEvent? {
        if (bytes.size <= 9 || (bytes[0].toInt() and 0xFF) != BeyPassConstants.HDR_ATTACH_DETACH) {
            return null
        }
        val state = bytes[3].toInt() and 0xFF
        val attached = (state and 0x0F) == 0x04
        val adc = bytes[4].toInt() and 0xFF
        val mv = if (adc in A0_BATTERY_ADC_RANGE) adc * 16 else null
        val pct = mv?.let(::batteryPercent)
        return BeyPassAttachEvent(
            rawStateByte = state,
            isAttached = attached,
            rawBatteryADC = adc,
            batteryMilliVolts = mv,
            batteryPercent = pct,
        )
    }

    /** True when [previousState] -> [currentState] transitions from attached (`0x_4`) to released (`0x_0`). */
    fun isReleaseTransition(previousState: Int?, currentState: Int): Boolean {
        if (previousState == null) return false
        return (previousState and 0x0F) == 0x04 && (currentState and 0x0F) == 0x00
    }

    /**
     * Reassemble `0x70..0x73` packets into a launch velocity curve.
     *
     * Each uint16 LE channel is `nRefs`, the count of 8µs ticks for one launcher rotation:
     * - `dt_ms = nRefs / 125.0`
     * - `rpm   = 7_500_000 / nRefs`
     */
    fun parseProfile(packets: Map<Int, ByteArray>): BeyPassLaunchProfile? {
        val points = ArrayList<BeyPassProfilePoint>(32)
        var elapsed = 0.0

        for (header in BeyPassConstants.HDR_PROFILE_FIRST..BeyPassConstants.HDR_PROFILE_LAST) {
            val pkt = packets[header] ?: return null
            if (pkt.size < 17) return null
            var offset = 1
            while (offset <= 15) {
                val ticks = u16le(pkt, offset)
                if (ticks > 0) {
                    val rpm = BeyPassConstants.PROFILE_RPM_NUMERATOR / ticks
                    if (rpm in 1..BeyPassConstants.MAX_VALID_SP) {
                        elapsed += ticks.toDouble() / BeyPassConstants.PROFILE_TICKS_PER_MS
                        points.add(BeyPassProfilePoint(ticks = ticks, rpm = rpm, elapsedMs = elapsed))
                    }
                }
                offset += 2
            }
        }

        if (points.size < 3) return null
        return BeyPassLaunchProfile(points = points)
    }

    /**
     * Reassemble `0xB0..0xB7` packets returned by `GET_DATA` (`0x74`) into a [BeyPassSnapshot].
     *
     * Enforces a strict completeness gate: every populated ring slot (`1..min(filled, 50)`) must
     * have its backing packet present with full bytes. Checksum (`0xB7[16]`) is surfaced as a
     * diagnostic boolean rather than dropping valid data.
     */
    fun parseSnapshot(packets: Map<Int, ByteArray>): BeyPassSnapshot? {
        val b7 = packets[BeyPassConstants.HDR_CHECKSUM] ?: return null
        if (b7.size <= 16) return null
        val b6 = packets[BeyPassConstants.HDR_LIST_LAST] ?: return null
        if (b6.size <= 11) return null

        var sum = 0
        for (h in BeyPassConstants.HDR_LIST_FIRST..BeyPassConstants.HDR_LIST_LAST) {
            val p = packets[h] ?: continue
            val limit = minOf(p.size, 17)
            for (i in 1 until limit) {
                sum += p[i].toInt() and 0xFF
            }
        }
        val checksumMatched = (sum and 0xFF) == (b7[16].toInt() and 0xFF)

        val maxSP = u16le(b6, 7)
        val shootCount = u16le(b6, 9)
        val filled = minOf(u16le(b6, 11), BeyPassConstants.MAX_RING_SLOTS)

        val launches = ArrayList<BeyPassLaunch>(filled)
        for (k in 1..filled) {
            val pktHeader = ((k - 1) ushr 3) + BeyPassConstants.HDR_LIST_FIRST
            val offset = ((k - 1) and 7) * 2 + 1
            val pkt = packets[pktHeader] ?: return null
            if (pkt.size <= offset + 1) return null
            launches.add(BeyPassLaunch(index = k, sp = u16le(pkt, offset)))
        }

        return BeyPassSnapshot(
            maxSP = maxSP,
            shootCount = shootCount,
            launches = launches,
            checksumMatched = checksumMatched,
        )
    }
}

/**
 * Speculative fallback voltage detector on `GET_HEADER` replies for firmware revisions
 * that expose neither GATT `0x2A19` nor `0xA0` offset-4 ADC.
 */
class BeyPassHeaderBatteryProbe {
    companion object {
        val VALID_MV_RANGE: IntRange = 1700..3400
        const val REQUIRED_STABLE_HITS = 5
        const val MAX_JITTER_MV = 60
    }

    private val candidates = HashMap<Int, Pair<Int, Int>>()
    var adoptedOffset: Int? = null
        private set

    fun resetCandidates() {
        candidates.clear()
    }

    fun ingest(bytes: ByteArray): Int? {
        adoptedOffset?.let { off ->
            if (off + 1 >= bytes.size) return null
            val mv = BeyPassProtocol.u16le(bytes, off)
            if (mv !in VALID_MV_RANGE) {
                adoptedOffset = null
                candidates.clear()
                return null
            }
            return BeyPassProtocol.batteryPercent(mv)
        }

        for (off in 1..6) {
            if (off + 1 >= bytes.size) break
            val mv = BeyPassProtocol.u16le(bytes, off)
            if (mv !in VALID_MV_RANGE) {
                candidates.remove(off)
                continue
            }
            val prev = candidates[off]
            if (prev != null && kotlin.math.abs(prev.first - mv) <= MAX_JITTER_MV) {
                candidates[off] = mv to (prev.second + 1)
            } else {
                candidates[off] = mv to 1
            }
        }

        val survivors = candidates.entries.filter { it.value.second >= REQUIRED_STABLE_HITS }
        if (survivors.size == 1) {
            val winner = survivors.first()
            adoptedOffset = winner.key
            return BeyPassProtocol.batteryPercent(winner.value.first)
        }
        return null
    }
}
