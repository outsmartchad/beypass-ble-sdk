import Foundation

// MARK: - Protocol Constants

/// Protocol constants for the Takara Tomy BeyBattle Pass (BX-09, advertised as `BEYBLADE_TOOL01`).
public enum BeyPassConstants {
  /// Advertised BLE local name when powered on.
  public static let deviceName = "BEYBLADE_TOOL01"

  /// Vendor GATT service UUID carrying the write and notify characteristics.
  public static let mainServiceUUIDString = "55c40000-f8eb-11ec-b939-0242ac120002"

  /// Standard Battery Service (180F) and Battery Level characteristic (2A19), probed as optional fallback.
  public static let batteryServiceUUIDString = "180F"
  public static let batteryCharacteristicUUIDString = "2A19"

  // Outbound commands (single byte written to the vendor write characteristic)
  public static let cmdGetHeader: UInt8 = 0x51
  public static let cmdGetData: UInt8 = 0x74
  public static let cmdClear: UInt8 = 0x75

  // Inbound notification header tags (byte 0)
  public static let hdrAttachDetach: UInt8 = 0xA0
  public static let hdrListFirst: UInt8 = 0xB0
  public static let hdrListLast: UInt8 = 0xB6
  public static let hdrChecksum: UInt8 = 0xB7
  public static let hdrProfileFirst: UInt8 = 0x70
  public static let hdrProfileLast: UInt8 = 0x73

  /// Each profile channel counts 8µs sensor ticks per launcher rotation.
  /// `1 rotation / (nRefs * 8µs) * 60s = 7_500_000 / nRefs` [RPM].
  public static let profileRPMNumerator = 7_500_000

  /// `nRefs * 8µs` expressed in milliseconds (`nRefs / 125.0`).
  public static let profileTicksPerMillisecond = 125.0

  /// Maximum plausible Shoot Power reading reported by the Pass.
  public static let maxValidSP = 32_767

  /// Ring-buffer capacity on the Pass hardware.
  public static let maxRingSlots = 50
}

// MARK: - Domain Models

public enum BeyPassConnectionState: Equatable, Sendable {
  case idle
  case unauthorized
  case poweredOff
  case scanning
  case connecting
  case connected
  case failed(String)
}

/// One launch stored in the Pass's 50-slot ring buffer (`index` is 1-based, oldest -> newest).
public struct BeyPassLaunch: Identifiable, Hashable, Codable, Sendable {
  public let index: Int
  public let sp: Int
  public var id: Int { index }

  public init(index: Int, sp: Int) {
    self.index = index
    self.sp = sp
  }
}

/// Full snapshot assembled from `0xB0..0xB7` packets returned by `GET_DATA` (`0x74`).
public struct BeyPassSnapshot: Equatable, Codable, Sendable {
  public let maxSP: Int
  public let shootCount: Int
  public let launches: [BeyPassLaunch]
  public let checksumMatched: Bool

  public var latestSP: Int { launches.last?.sp ?? 0 }

  public init(
    maxSP: Int,
    shootCount: Int,
    launches: [BeyPassLaunch],
    checksumMatched: Bool = true
  ) {
    self.maxSP = maxSP
    self.shootCount = shootCount
    self.launches = launches
    self.checksumMatched = checksumMatched
  }
}

/// One discrete rotation sample along the launch velocity curve (`0x70..0x73`).
public struct BeyPassProfilePoint: Equatable, Codable, Sendable {
  /// Raw 8µs tick period (`nRefs`) measured for this rotation.
  public let ticks: Int
  /// Instantaneous rotational speed (`7_500_000 / ticks`).
  public let rpm: Int
  /// Cumulative elapsed milliseconds from the start of the pull (non-uniform spacing).
  public let elapsedMs: Double

  public init(ticks: Int, rpm: Int, elapsedMs: Double) {
    self.ticks = ticks
    self.rpm = rpm
    self.elapsedMs = elapsedMs
  }
}

/// Complete decoded velocity curve for the most recent launch.
public struct BeyPassLaunchProfile: Equatable, Codable, Sendable {
  public let points: [BeyPassProfilePoint]

  public var speeds: [Int] { points.map(\.rpm) }
  public var elapsedTimesMs: [Double] { points.map(\.elapsedMs) }
  public var initialRPM: Int { points.first?.rpm ?? 0 }
  public var peakRPM: Int { points.map(\.rpm).max() ?? 0 }
  public var finalRPM: Int { points.last?.rpm ?? 0 }
  public var totalDurationMs: Double { points.last?.elapsedMs ?? 0 }

  /// Peak-to-mean consistency ratio (0.0...1.0), useful for launch smoothness diagnostics.
  public var stabilityRatio: Double {
    guard !points.isEmpty, peakRPM > 0 else { return 0 }
    let mean = Double(points.reduce(0) { $0 + $1.rpm }) / Double(points.count)
    return min(1.0, max(0.0, mean / Double(peakRPM)))
  }

  public init(points: [BeyPassProfilePoint]) {
    self.points = points
  }
}

/// Decoded `0xA0` attach/detach + battery telemetry notification.
public struct BeyPassAttachEvent: Equatable, Sendable {
  public let rawStateByte: UInt8
  public let isAttached: Bool
  /// Raw 8-bit ADC reading at byte offset 4 (`16 mV / LSB`).
  public let rawBatteryADC: UInt8
  /// Calibrated millivolts if `rawBatteryADC` falls inside the valid 2×AAA envelope (1.70–3.39 V).
  public let batteryMilliVolts: Int?
  /// Calibrated alkaline percentage (0...100), nil when ADC is outside envelope.
  public let batteryPercent: Int?

  public init(
    rawStateByte: UInt8,
    isAttached: Bool,
    rawBatteryADC: UInt8,
    batteryMilliVolts: Int?,
    batteryPercent: Int?
  ) {
    self.rawStateByte = rawStateByte
    self.isAttached = isAttached
    self.rawBatteryADC = rawBatteryADC
    self.batteryMilliVolts = batteryMilliVolts
    self.batteryPercent = batteryPercent
  }
}
