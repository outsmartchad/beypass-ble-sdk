#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation
import Observation

/// Nonisolated cleanup bag so `@MainActor` client deallocation always cancels active BLE scans/links.
private final class BleCleanupBag {
  weak var central: CBCentralManager?
  weak var peripheral: CBPeripheral?

  deinit {
    if let central, central.isScanning { central.stopScan() }
    if let central, let peripheral { central.cancelPeripheralConnection(peripheral) }
  }
}

/// Native CoreBluetooth client for the Takara Tomy BeyBattle Pass (`BEYBLADE_TOOL01`).
///
/// Key hardware behaviors handled automatically:
/// - **No OS bonding**: connects GATT-direct to avoid spurious iOS PIN prompts.
/// - **Two-phase pull**: writes `0x51` (`GET_HEADER`) and waits for the reply before writing
///   `0x74` (`GET_DATA`), because back-to-back writes are dropped by the Pass firmware.
/// - **Post-release curve re-pulls**: re-syncs at `+1.8s` and `+4.3s` after a release edge
///   so the `0x70..0x73` RPM curve captures the *current* launch after the spool stops.
/// - **Idle keep-alive & auto-reconnect**: reads RSSI every 8s and transparently re-arms
///   `central.connect` on unexpected radio drops.
@Observable @MainActor
public final class BeyPassClient: NSObject {
  nonisolated private static let mainServiceUUID = CBUUID(string: BeyPassConstants.mainServiceUUIDString)
  nonisolated private static let batteryServiceUUID = CBUUID(string: BeyPassConstants.batteryServiceUUIDString)
  nonisolated private static let batteryCharUUID = CBUUID(string: BeyPassConstants.batteryCharacteristicUUIDString)

  // MARK: Observable State
  public private(set) var connectionState: BeyPassConnectionState = .idle
  public private(set) var deviceName: String?
  public private(set) var batteryPercent: Int?
  public private(set) var beyAttached: Bool?
  public private(set) var snapshot: BeyPassSnapshot?
  public private(set) var latestSP: Int = 0
  public private(set) var launchProfile: BeyPassLaunchProfile?
  public private(set) var debugLog: [String] = []

  /// Monotonic counter incremented on every newly detected launch (`shootCount` delta).
  public private(set) var launchTick: Int = 0
  /// Monotonic counter incremented on every assembled snapshot (even if equal to previous).
  public private(set) var snapshotTick: Int = 0
  /// Monotonic counter incremented whenever a fresh `0x70..0x73` RPM curve arrives.
  public private(set) var profileTick: Int = 0

  public var isConnected: Bool {
    if case .connected = connectionState { return true }
    return false
  }

  /// Optional callbacks for consumers that prefer closures over SwiftUI `@Observable` tracking.
  public var onNewLaunch: ((BeyPassSnapshot) -> Void)?
  public var onProfileUpdated: ((BeyPassLaunchProfile) -> Void)?

  // MARK: Private BLE Plumbing
  private var central: CBCentralManager?
  private var peripheral: CBPeripheral?
  private var writeChar: CBCharacteristic?
  private var writeType: CBCharacteristicWriteType = .withoutResponse
  private var notifyChar: CBCharacteristic?
  private var batteryCharRef: CBCharacteristic?
  private let bag = BleCleanupBag()

  private var listPackets: [UInt8: [UInt8]] = [:]
  private var profilePackets: [UInt8: [UInt8]] = [:]
  private var previousAttachState: UInt8?
  private var awaitingHeaderReply = false
  private var lastShootCount = 0
  private var hasCountBaseline = false
  private var pullStartedAt: Date?
  private var a0BatterySeen = false
  private var headerBatteryProbe = BeyPassHeaderBatteryProbe()

  private var pollTimer: Timer?
  private var keepAliveTimer: Timer?
  private var intentionalDisconnect = false

  public override init() {
    super.init()
  }

  // MARK: Public Lifecycle

  /// Start scanning for `BEYBLADE_TOOL01` and connect automatically when found.
  public func start() {
    intentionalDisconnect = false
    guard central == nil else {
      if central?.state == .poweredOn { beginScan() }
      return
    }
    let manager = CBCentralManager(delegate: self, queue: .main)
    central = manager
    bag.central = manager
    log("central manager created")
  }

  /// Disconnect cleanly and stop scanning / auto-reconnect timers.
  public func stop() {
    intentionalDisconnect = true
    pollTimer?.invalidate()
    pollTimer = nil
    keepAliveTimer?.invalidate()
    keepAliveTimer = nil
    if central?.isScanning == true { central?.stopScan() }
    if let peripheral { central?.cancelPeripheralConnection(peripheral) }
    peripheral = nil
    writeChar = nil
    notifyChar = nil
    batteryCharRef = nil
    awaitingHeaderReply = false
    listPackets.removeAll()
    profilePackets.removeAll()
    if case .connected = connectionState { connectionState = .idle }
    else if case .scanning = connectionState { connectionState = .idle }
  }

  /// Trigger a two-phase `GET_HEADER` -> `GET_DATA` pull. Ignored if a pull is already in-flight (< 3s).
  public func sync() {
    guard let writeChar, let peripheral, notifyChar?.isNotifying == true else { return }
    if let started = pullStartedAt, Date().timeIntervalSince(started) < 3.0 {
      return
    }
    pullStartedAt = Date()
    listPackets.removeAll()
    awaitingHeaderReply = true
    peripheral.writeValue(Data([BeyPassConstants.cmdGetHeader]), for: writeChar, type: writeType)
    log("-> GET_HEADER (0x51)")
  }

  /// Destructively erase the 50-launch ring buffer stored on the Pass hardware (`0x75`).
  public func clearPassHistory() {
    guard let writeChar, let peripheral else { return }
    peripheral.writeValue(Data([BeyPassConstants.cmdClear]), for: writeChar, type: writeType)
    log("-> CLEAR (0x75)")
  }

  // MARK: Internal Helpers

  private func beginScan() {
    guard central?.state == .poweredOn else { return }
    listPackets.removeAll()
    connectionState = .scanning
    // Unfiltered scan: some Pass units omit the vendor service UUID from advertisement packets.
    central?.scanForPeripherals(
      withServices: nil,
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
    )
    log("scanning for \(BeyPassConstants.deviceName)")
  }

  private func writeGetData() {
    guard let writeChar, let peripheral else { return }
    peripheral.writeValue(Data([BeyPassConstants.cmdGetData]), for: writeChar, type: writeType)
    log("-> GET_DATA (0x74)")
  }

  private func startPolling() {
    pollTimer?.invalidate()
    let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.sync() }
    }
    RunLoop.main.add(timer, forMode: .common)
    pollTimer = timer
  }

  private func startKeepAlive() {
    keepAliveTimer?.invalidate()
    let timer = Timer(timeInterval: 8.0, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, let p = self.peripheral, self.isConnected else { return }
        p.readRSSI()
        if let batt = self.batteryCharRef { p.readValue(for: batt) }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    keepAliveTimer = timer
  }

  private func adoptBatteryChar(_ char: CBCharacteristic, on peripheral: CBPeripheral) {
    batteryCharRef = char
    if char.properties.contains(.read) { peripheral.readValue(for: char) }
    if char.properties.contains(.notify) { peripheral.setNotifyValue(true, for: char) }
  }

  private func handleNotification(_ bytes: [UInt8]) {
    guard let header = bytes.first else { return }
    log("notify: " + bytes.map { String(format: "%02x", $0) }.joined())

    switch header {
    case BeyPassConstants.hdrAttachDetach:
      handleAttachDetach(bytes)

    case BeyPassConstants.hdrListFirst...BeyPassConstants.hdrChecksum:
      listPackets[header] = bytes
      if header == BeyPassConstants.hdrChecksum {
        assembleSnapshot()
      }

    case BeyPassConstants.hdrProfileFirst...BeyPassConstants.hdrProfileLast:
      profilePackets[header] = bytes
      if header == BeyPassConstants.hdrProfileLast {
        assembleProfile()
      }

    default:
      if awaitingHeaderReply {
        awaitingHeaderReply = false
        if batteryCharRef == nil, !a0BatterySeen,
           let pct = headerBatteryProbe.ingest(bytes) {
          batteryPercent = pct
        }
        writeGetData()
      }
    }
  }

  private func handleAttachDetach(_ bytes: [UInt8]) {
    guard let event = BeyPassProtocol.parseAttachDetach(bytes) else { return }
    beyAttached = event.isAttached
    if let pct = event.batteryPercent {
      a0BatterySeen = true
      batteryPercent = pct
    }
    if BeyPassProtocol.isReleaseTransition(previousState: previousAttachState, currentState: event.rawStateByte) {
      log("release edge detected -> syncing + scheduled profile re-pulls")
      sync()
      Task { [weak self] in
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        await MainActor.run { self?.sync() }
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        await MainActor.run { self?.sync() }
      }
    }
    previousAttachState = event.rawStateByte
  }

  private func assembleProfile() {
    defer { profilePackets.removeAll() }
    guard let profile = BeyPassProtocol.parseProfile(packets: profilePackets) else {
      log("partial or empty SP profile dropped")
      return
    }
    launchProfile = profile
    profileTick += 1
    onProfileUpdated?(profile)
    log("profile: \(profile.points.count) pts, peak \(profile.peakRPM) rpm, \(Int(profile.totalDurationMs))ms")
  }

  private func assembleSnapshot() {
    defer {
      listPackets.removeAll()
      pullStartedAt = nil
    }
    guard let snap = BeyPassProtocol.parseSnapshot(packets: listPackets) else {
      log("partial GET_DATA response dropped")
      return
    }
    if !snap.checksumMatched {
      log("checksum mismatch (diagnostic only; proceeding)")
    }
    snapshot = snap
    latestSP = snap.latestSP
    snapshotTick += 1

    if !hasCountBaseline {
      hasCountBaseline = true
      lastShootCount = snap.shootCount
    } else if snap.shootCount > lastShootCount {
      lastShootCount = snap.shootCount
      launchTick += 1
      onNewLaunch?(snap)
      log("NEW LAUNCH shootCount=\(snap.shootCount) latestSP=\(snap.latestSP)")
    } else if snap.shootCount < lastShootCount {
      lastShootCount = snap.shootCount
      log("shootCount reset -> re-baselined to \(snap.shootCount)")
    }
  }

  private func log(_ line: String) {
    debugLog.append(line)
    if debugLog.count > 200 { debugLog.removeFirst(debugLog.count - 200) }
  }
}

// MARK: - CBCentralManagerDelegate

extension BeyPassClient: CBCentralManagerDelegate {
  nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
    MainActor.assumeIsolated {
      switch central.state {
      case .poweredOn: beginScan()
      case .unauthorized: connectionState = .unauthorized
      case .poweredOff: connectionState = .poweredOff
      default: connectionState = .idle
      }
    }
  }

  nonisolated public func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    guard let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name,
          advName == BeyPassConstants.deviceName
    else { return }
    MainActor.assumeIsolated {
      guard self.peripheral == nil else { return }
      central.stopScan()
      self.peripheral = peripheral
      self.bag.peripheral = peripheral
      self.deviceName = advName
      peripheral.delegate = self
      connectionState = .connecting
      central.connect(peripheral, options: nil)
      log("found \(advName) (RSSI \(RSSI)) -> connecting")
    }
  }

  nonisolated public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    MainActor.assumeIsolated {
      log("connected -> discovering services")
      peripheral.discoverServices(nil)
    }
  }

  nonisolated public func centralManager(
    _ central: CBCentralManager,
    didFailToConnect peripheral: CBPeripheral,
    error: Error?
  ) {
    MainActor.assumeIsolated {
      connectionState = .failed(error?.localizedDescription ?? "connect failed")
      self.peripheral = nil
    }
  }

  nonisolated public func centralManager(
    _ central: CBCentralManager,
    didDisconnectPeripheral peripheral: CBPeripheral,
    error: Error?
  ) {
    MainActor.assumeIsolated {
      pollTimer?.invalidate()
      pollTimer = nil
      keepAliveTimer?.invalidate()
      keepAliveTimer = nil
      awaitingHeaderReply = false
      listPackets.removeAll()
      profilePackets.removeAll()
      pullStartedAt = nil
      headerBatteryProbe.resetCandidates()
      writeChar = nil
      notifyChar = nil
      batteryCharRef = nil

      if intentionalDisconnect {
        self.peripheral = nil
        if case .connected = connectionState { connectionState = .idle }
        return
      }

      log("link dropped -> auto-reconnecting")
      connectionState = .connecting
      central.connect(peripheral, options: [
        CBConnectPeripheralOptionNotifyOnConnectionKey: true,
        CBConnectPeripheralOptionNotifyOnDisconnectionKey: true,
      ])
    }
  }
}

// MARK: - CBPeripheralDelegate

extension BeyPassClient: CBPeripheralDelegate {
  nonisolated public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    MainActor.assumeIsolated {
      for service in peripheral.services ?? [] {
        peripheral.discoverCharacteristics(nil, for: service)
      }
    }
  }

  nonisolated public func peripheral(
    _ peripheral: CBPeripheral,
    didDiscoverCharacteristicsFor service: CBService,
    error: Error?
  ) {
    MainActor.assumeIsolated {
      guard let chars = service.characteristics else { return }

      if service.uuid == Self.batteryServiceUUID {
        if let batt = chars.first(where: { $0.uuid == Self.batteryCharUUID }) {
          adoptBatteryChar(batt, on: peripheral)
        }
        return
      }

      if writeChar != nil, batteryCharRef == nil,
         let batt = chars.first(where: {
           $0.uuid == Self.batteryCharUUID && $0 != writeChar && $0 != notifyChar
         }) {
        adoptBatteryChar(batt, on: peripheral)
        return
      }

      guard writeChar == nil, chars.count >= 2 else { return }
      let std: Set<String> = ["1800", "1801", "180A", "180F"]
      let upper = service.uuid.uuidString.uppercased()
      let isStandard = std.contains(upper) || upper.hasPrefix("00001")
      guard service.uuid == Self.mainServiceUUID || !isStandard else { return }

      // Bind by characteristic capability flags rather than discovery order.
      let notify = chars.first { $0.properties.contains(.notify) || $0.properties.contains(.indicate) }
      let write = chars.first {
        $0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write)
      }
      guard let notify, let write else { return }

      notifyChar = notify
      writeChar = write
      writeType = write.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
      peripheral.setNotifyValue(true, for: notify)
      connectionState = .connected
      log("bound write=\(write.uuid) notify=\(notify.uuid)")
    }
  }

  nonisolated public func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateNotificationStateFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    MainActor.assumeIsolated {
      guard characteristic.uuid == notifyChar?.uuid, characteristic.isNotifying else { return }
      sync()
      startPolling()
      startKeepAlive()
      if batteryCharRef == nil {
        peripheral.discoverServices(nil)
      }
    }
  }

  nonisolated public func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    MainActor.assumeIsolated {
      guard let data = characteristic.value else { return }
      if characteristic.uuid == Self.batteryCharUUID, let first = data.first {
        batteryPercent = Int(first)
        return
      }
      guard characteristic.uuid == notifyChar?.uuid else { return }
      handleNotification([UInt8](data))
    }
  }
}
#endif
