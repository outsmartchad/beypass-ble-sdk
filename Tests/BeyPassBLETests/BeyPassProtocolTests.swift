import XCTest
@testable import BeyPassBLE

final class BeyPassProtocolTests: XCTestCase {
  func testAttachDetachAndBatteryADCCalibration() throws {
    // 0xC9 = 201 -> 201 * 16 = 3216 mV -> (3216 - 2000) * 100 / 1400 = 86%
    let attachedPacket: [UInt8] = [
      0xA0, 0x00, 0x00, 0x04, 0xC9, 0x00, 0x00,
      0x88, 0x13, // maxSP = 5000
      0x2A, 0x00, // shootCount = 42
      0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ]
    let ev = try XCTUnwrap(BeyPassProtocol.parseAttachDetach(attachedPacket))
    XCTAssertTrue(ev.isAttached)
    XCTAssertEqual(ev.batteryMilliVolts, 3216)
    XCTAssertEqual(ev.batteryPercent, 86)

    // 0xC1 = 193 -> 3088 mV -> 77%
    var releasedPacket = attachedPacket
    releasedPacket[3] = 0x00
    releasedPacket[4] = 0xC1
    let ev2 = try XCTUnwrap(BeyPassProtocol.parseAttachDetach(releasedPacket))
    XCTAssertFalse(ev2.isAttached)
    XCTAssertEqual(ev2.batteryMilliVolts, 3088)
    XCTAssertEqual(ev2.batteryPercent, 77)
    XCTAssertTrue(BeyPassProtocol.isReleaseTransition(previousState: ev.rawStateByte, currentState: ev2.rawStateByte))
    XCTAssertFalse(BeyPassProtocol.isReleaseTransition(previousState: ev2.rawStateByte, currentState: ev.rawStateByte))
  }

  func testBatteryADCOutOfEnvelopeReturnsNil() throws {
    let packet: [UInt8] = [0xA0, 0x00, 0x00, 0x04, 0xFF, 0, 0, 0, 0, 0, 0]
    let ev = try XCTUnwrap(BeyPassProtocol.parseAttachDetach(packet))
    XCTAssertNil(ev.batteryMilliVolts)
    XCTAssertNil(ev.batteryPercent)
  }

  func testVelocityProfileDecodingReciprocalPeriodMath() throws {
    // nRefs = 1500 -> 12.0 ms -> 7_500_000 / 1500 = 5000 RPM
    // nRefs = 750  ->  6.0 ms -> 7_500_000 / 750  = 10000 RPM
    // nRefs = 1000 ->  8.0 ms -> 7_500_000 / 1000 = 7500 RPM
    // nRefs = 0    -> unused overflow slot (skipped)
    func makeProfilePacket(_ header: UInt8, _ values: [UInt16]) -> [UInt8] {
      var out = [UInt8](repeating: 0, count: 17)
      out[0] = header
      for (i, v) in values.prefix(8).enumerated() {
        out[1 + i * 2] = UInt8(v & 0xFF)
        out[2 + i * 2] = UInt8(v >> 8)
      }
      return out
    }

    let packets: [UInt8: [UInt8]] = [
      0x70: makeProfilePacket(0x70, [1500, 750, 1000, 0, 0, 0, 0, 0]),
      0x71: makeProfilePacket(0x71, [0, 0, 0, 0, 0, 0, 0, 0]),
      0x72: makeProfilePacket(0x72, [0, 0, 0, 0, 0, 0, 0, 0]),
      0x73: makeProfilePacket(0x73, [0, 0, 0, 0, 0, 0, 0, 0]),
    ]

    let profile = try XCTUnwrap(BeyPassProtocol.parseProfile(packets: packets))
    XCTAssertEqual(profile.speeds, [5000, 10000, 7500])
    XCTAssertEqual(profile.initialRPM, 5000)
    XCTAssertEqual(profile.peakRPM, 10000)
    XCTAssertEqual(profile.finalRPM, 7500)
    XCTAssertEqual(profile.elapsedTimesMs[0], 12.0, accuracy: 0.001)
    XCTAssertEqual(profile.elapsedTimesMs[1], 18.0, accuracy: 0.001)
    XCTAssertEqual(profile.elapsedTimesMs[2], 26.0, accuracy: 0.001)
    XCTAssertEqual(profile.stabilityRatio, 0.75, accuracy: 0.001)
  }

  func testSnapshotRingAssemblySlotBoundaryAndCompletenessGate() throws {
    // 10 launches -> spans 0xB0 (slots 1..8) and 0xB1 (slots 9..10)
    let values: [UInt16] = [4100, 5200, 6300, 7400, 8500, 9600, 10700, 11800, 9200, 12500]
    var packets: [UInt8: [UInt8]] = [:]
    for h: UInt8 in 0xB0...0xB6 {
      packets[h] = [UInt8](repeating: 0, count: 17)
      packets[h]?[0] = h
    }
    for (idx, sp) in values.enumerated() {
      let k = idx + 1
      let pkt = UInt8((k - 1) >> 3) + 0xB0
      let off = ((k - 1) & 7) * 2 + 1
      packets[pkt]?[off] = UInt8(sp & 0xFF)
      packets[pkt]?[off + 1] = UInt8(sp >> 8)
    }
    // B6 metadata: maxSP=12500 (7..8), shootCount=42 (9..10), filled=10 (11..12)
    packets[0xB6]?[7] = UInt8(12500 & 0xFF)
    packets[0xB6]?[8] = UInt8(12500 >> 8)
    packets[0xB6]?[9] = 42
    packets[0xB6]?[10] = 0
    packets[0xB6]?[11] = 10
    packets[0xB6]?[12] = 0

    // Compute exact diagnostic checksum into B7[16]
    var sum = 0
    for h: UInt8 in 0xB0...0xB6 {
      for i in 1..<17 { sum += Int(packets[h]![i]) }
    }
    var b7 = [UInt8](repeating: 0, count: 17)
    b7[0] = 0xB7
    b7[16] = UInt8(sum & 0xFF)
    packets[0xB7] = b7

    let snap = try XCTUnwrap(BeyPassProtocol.parseSnapshot(packets: packets))
    XCTAssertTrue(snap.checksumMatched)
    XCTAssertEqual(snap.maxSP, 12500)
    XCTAssertEqual(snap.shootCount, 42)
    XCTAssertEqual(snap.launches.count, 10)
    XCTAssertEqual(snap.launches[7].sp, 11800) // slot 8 boundary
    XCTAssertEqual(snap.launches[8].sp, 9200)  // slot 9 in 0xB1
    XCTAssertEqual(snap.latestSP, 12500)

    // Drop 0xB1 -> completeness gate must reject partial response
    packets.removeValue(forKey: 0xB1)
    XCTAssertNil(BeyPassProtocol.parseSnapshot(packets: packets))
  }

  func testHeaderBatteryProbeAdoptsUniqueStableVoltage() {
    var probe = BeyPassHeaderBatteryProbe()
    var pkt = [UInt8](repeating: 0, count: 17)
    pkt[0] = 0x51
    // Put 3100 mV (0x0C1C) at offset 2
    pkt[2] = 0x1C
    pkt[3] = 0x0C

    for _ in 0..<4 {
      XCTAssertNil(probe.ingest(pkt))
    }
    let pct = probe.ingest(pkt)
    XCTAssertEqual(probe.adoptedOffset, 2)
    XCTAssertEqual(pct, 78) // (3100 - 2000) * 100 / 1400 = 78
  }
}
