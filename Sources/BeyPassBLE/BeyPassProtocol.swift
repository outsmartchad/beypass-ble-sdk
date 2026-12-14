import Foundation

/// Pure, platform-agnostic packet decoder for the Takara Tomy BeyBattle Pass BLE protocol.
///
/// Decoupled from CoreBluetooth so every byte offset, curve equation, and edge case can be
/// unit-tested deterministically without physical hardware.
public enum BeyPassProtocol {
  /// Valid 8-bit ADC envelope at `0xA0` offset 4 (`106 * 16 = 1696 mV` .. `212 * 16 = 3392 mV`).
  public static let a0BatteryADCRange = 106...212

  /// Read an unsigned 16-bit little-endian integer at `offset`.
  @inline(__always)
  public static func u16le(_ bytes: [UInt8], _ offset: Int) -> Int {
    guard offset >= 0, offset + 1 < bytes.count else { return 0 }
    return (Int(bytes[offset + 1]) << 8) | Int(bytes[offset])
  }

  /// Map 2×AAA alkaline pack voltage (2.00 V – 3.40 V) to 0...100%.
  ///
  /// Two-point calibrated on real hardware against reference meter readings:
  /// - `0xC9` (`201 * 16 = 3216 mV`) -> `86%–87%`
  /// - `0xC1` (`193 * 16 = 3088 mV`) -> `77%–78%`
  public static func batteryPercent(fromMilliVolts mv: Int) -> Int {
    max(0, min(100, (mv - 2000) * 100 / 1400))
  }

  /// Parse a `0xA0` attach/detach event packet.
  ///
  /// - Offset 3 low nibble: `0x04` = bey attached on launcher, `0x00` = released/detached.
  /// - Offset 4: 8-bit live battery ADC at `16 mV / LSB`.
  public static func parseAttachDetach(_ bytes: [UInt8]) -> BeyPassAttachEvent? {
    guard bytes.count > 9, bytes[0] == BeyPassConstants.hdrAttachDetach else { return nil }
    let state = bytes[3]
    let attached = (state & 0x0F) == 0x04
    let adc = bytes[4]
    let mv: Int? = a0BatteryADCRange.contains(Int(adc)) ? Int(adc) * 16 : nil
    let pct = mv.map(batteryPercent(fromMilliVolts:))
    return BeyPassAttachEvent(
      rawStateByte: state,
      isAttached: attached,
      rawBatteryADC: adc,
      batteryMilliVolts: mv,
      batteryPercent: pct
    )
  }

  /// Returns `true` when `previous` -> `current` transitions from attached (`0x_4`) to released (`0x_0`).
  public static func isReleaseTransition(previousState: UInt8?, currentState: UInt8) -> Bool {
    guard let prev = previousState else { return false }
    return (prev & 0x0F) == 0x04 && (currentState & 0x0F) == 0x00
  }

  /// Reassemble the 4 profile packets (`0x70..0x73`) into a launch velocity curve.
  ///
  /// Each of the 32 uint16 LE channels is `nRefs`, the count of 8µs ticks for ONE launcher
  /// rotation (a **period**, not speed):
  /// ```
  /// dt_ms = nRefs / 125.0
  /// rpm   = 7_500_000 / nRefs
  /// ```
  /// Channels with `nRefs == 0` indicate overflow / unused tail slots and are skipped.
  /// Returns `nil` if any of `0x70..0x73` is missing/short or fewer than 3 valid points exist.
  public static func parseProfile(packets: [UInt8: [UInt8]]) -> BeyPassLaunchProfile? {
    var points: [BeyPassProfilePoint] = []
    points.reserveCapacity(32)
    var elapsed = 0.0

    for header in BeyPassConstants.hdrProfileFirst...BeyPassConstants.hdrProfileLast {
      guard let pkt = packets[header], pkt.count >= 17 else { return nil }
      for off in stride(from: 1, through: 15, by: 2) {
        let ticks = u16le(pkt, off)
        guard ticks > 0 else { continue }
        let rpm = BeyPassConstants.profileRPMNumerator / ticks
        guard (1...BeyPassConstants.maxValidSP).contains(rpm) else { continue }
        elapsed += Double(ticks) / BeyPassConstants.profileTicksPerMillisecond
        points.append(BeyPassProfilePoint(ticks: ticks, rpm: rpm, elapsedMs: elapsed))
      }
    }

    guard points.count >= 3 else { return nil }
    return BeyPassLaunchProfile(points: points)
  }

  /// Reassemble `0xB0..0xB7` packets returned by `GET_DATA` (`0x74`) into a `BeyPassSnapshot`.
  ///
  /// Enforces a strict completeness gate: every populated ring slot (`1...min(filled, 50)`)
  /// must have its backing packet present with full bytes, preventing truncated pulls from
  /// zeroing out UI state. Checksum (`0xB7[16]`) is reported as a diagnostic boolean rather
  /// than dropping valid data across firmware revisions.
  public static func parseSnapshot(packets: [UInt8: [UInt8]]) -> BeyPassSnapshot? {
    guard let b7 = packets[BeyPassConstants.hdrChecksum], b7.count > 16 else { return nil }
    guard let b6 = packets[BeyPassConstants.hdrListLast], b6.count > 11 else { return nil }

    var sum = 0
    for h in BeyPassConstants.hdrListFirst...BeyPassConstants.hdrListLast {
      guard let p = packets[h] else { continue }
      for i in 1..<min(p.count, 17) {
        sum += Int(p[i])
      }
    }
    let checksumMatched = (sum & 0xFF) == Int(b7[16])

    let maxSP = u16le(b6, 7)
    let shootCount = u16le(b6, 9)
    let filled = min(u16le(b6, 11), BeyPassConstants.maxRingSlots)

    var launches: [BeyPassLaunch] = []
    launches.reserveCapacity(filled)
    if filled > 0 {
      for k in 1...filled {
        let pktHeader = UInt8((k - 1) >> 3) + BeyPassConstants.hdrListFirst
        let offset = ((k - 1) & 7) * 2 + 1
        guard let pkt = packets[pktHeader], pkt.count > offset + 1 else {
          return nil
        }
        launches.append(BeyPassLaunch(index: k, sp: u16le(pkt, offset)))
      }
    }

    return BeyPassSnapshot(
      maxSP: maxSP,
      shootCount: shootCount,
      launches: launches,
      checksumMatched: checksumMatched
    )
  }
}

/// Speculative fallback voltage detector on `GET_HEADER` replies for firmware revisions
/// that do not expose either GATT `0x2A19` or `0xA0` offset-4 ADC.
public struct BeyPassHeaderBatteryProbe: Sendable {
  public static let validMilliVoltRange = 1700...3400
  public static let requiredStableHits = 5
  public static let maxJitterMilliVolts = 60

  private var candidates: [Int: (mv: Int, hits: Int)] = [:]
  public private(set) var adoptedOffset: Int?

  public init() {}

  public mutating func resetCandidates() {
    candidates.removeAll()
  }

  /// Feed one `GET_HEADER` reply packet; returns calibrated battery % if unambiguously adopted.
  public mutating func ingest(_ bytes: [UInt8]) -> Int? {
    if let off = adoptedOffset {
      guard off + 1 < bytes.count else { return nil }
      let mv = BeyPassProtocol.u16le(bytes, off)
      guard Self.validMilliVoltRange.contains(mv) else {
        adoptedOffset = nil
        candidates.removeAll()
        return nil
      }
      return BeyPassProtocol.batteryPercent(fromMilliVolts: mv)
    }

    for off in 1...6 {
      guard off + 1 < bytes.count else { break }
      let mv = BeyPassProtocol.u16le(bytes, off)
      guard Self.validMilliVoltRange.contains(mv) else {
        candidates[off] = nil
        continue
      }
      if let prev = candidates[off], abs(prev.mv - mv) <= Self.maxJitterMilliVolts {
        candidates[off] = (mv, prev.hits + 1)
      } else {
        candidates[off] = (mv, 1)
      }
    }

    let survivors = candidates.filter { $0.value.hits >= Self.requiredStableHits }
    if survivors.count == 1, let winner = survivors.first {
      adoptedOffset = winner.key
      return BeyPassProtocol.batteryPercent(fromMilliVolts: winner.value.mv)
    }
    return nil
  }
}
