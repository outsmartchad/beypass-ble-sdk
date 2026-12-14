#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation

// BeyBattle Pass diagnostic probe (macOS CoreBluetooth CLI).
// Discovers BEYBLADE_TOOL01, dumps the complete GATT table, subscribes to all
// notify characteristics, and walks the read-only handshake (0x51 -> 0x74).
// Never sends 0x75 (CLEAR).

let deviceName = "BEYBLADE_TOOL01"
let runSeconds: TimeInterval = 55

func ts() -> String {
  let f = DateFormatter()
  f.dateFormat = "HH:mm:ss.SSS"
  return f.string(from: Date())
}

func log(_ s: String) {
  print("[\(ts())] \(s)")
  fflush(stdout)
}

func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

final class Probe: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
  var central: CBCentralManager!
  var target: CBPeripheral?
  var writeChar: CBCharacteristic?
  var pendingDiscovery = 0
  var pullCount = 0

  func start() {
    central = CBCentralManager(delegate: self, queue: .main)
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    switch central.state {
    case .poweredOn:
      log("Bluetooth ON — scanning for \(deviceName)")
      central.scanForPeripherals(withServices: nil, options: nil)
    case .unauthorized:
      log("ERROR: Bluetooth permission denied (System Settings -> Privacy & Security -> Bluetooth)")
      exit(2)
    case .poweredOff:
      log("ERROR: Bluetooth is powered off")
      exit(2)
    default:
      log("central state: \(central.state.rawValue)")
    }
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
    guard name == deviceName else { return }
    log("FOUND \(name) rssi=\(RSSI)")
    central.stopScan()
    target = peripheral
    peripheral.delegate = self
    central.connect(peripheral, options: nil)
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    log("connected — discovering GATT services")
    peripheral.discoverServices(nil)
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    log("connect failed: \(error?.localizedDescription ?? "unknown")")
    exit(1)
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    log("disconnected: \(error?.localizedDescription ?? "clean")")
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard let services = peripheral.services else { return }
    log("=== GATT TABLE: \(services.count) services ===")
    pendingDiscovery = services.count
    for s in services {
      log("SERVICE \(s.uuid.uuidString) primary=\(s.isPrimary)")
      peripheral.discoverCharacteristics(nil, for: s)
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didDiscoverCharacteristicsFor service: CBService,
    error: Error?
  ) {
    for c in service.characteristics ?? [] {
      var props: [String] = []
      if c.properties.contains(.read) { props.append("read") }
      if c.properties.contains(.write) { props.append("write") }
      if c.properties.contains(.writeWithoutResponse) { props.append("writeNR") }
      if c.properties.contains(.notify) { props.append("notify") }
      if c.properties.contains(.indicate) { props.append("indicate") }
      log("  CHAR \(service.uuid.uuidString)/\(c.uuid.uuidString) [\(props.joined(separator: ","))]")
      peripheral.discoverDescriptors(for: c)
      if c.properties.contains(.read) { peripheral.readValue(for: c) }
      if c.properties.contains(.notify) || c.properties.contains(.indicate) {
        peripheral.setNotifyValue(true, for: c)
      }
      if c.uuid.uuidString.lowercased().hasPrefix("55c4"),
         c.properties.contains(.writeWithoutResponse) || c.properties.contains(.write) {
        writeChar = c
      }
    }
    pendingDiscovery -= 1
    if pendingDiscovery == 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { self.sendHeader() }
    }
  }

  func sendHeader() {
    guard let wc = writeChar, let t = target else {
      log("no vendor write characteristic found — passive capture only")
      return
    }
    let type: CBCharacteristicWriteType =
      wc.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
    pullCount += 1
    log("-> pull #\(pullCount): 0x51 then 0x74")
    t.writeValue(Data([0x51]), for: wc, type: type)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
      t.writeValue(Data([0x74]), for: wc, type: type)
    }
    if pullCount < 12 {
      DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self.sendHeader() }
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    if let error {
      log("VALUE ERR \(characteristic.uuid.uuidString): \(error.localizedDescription)")
      return
    }
    let v = characteristic.value ?? Data()
    if v.count >= 11, v[0] == 0xA0 {
      let maxSP = Int(v[8]) << 8 | Int(v[7])
      let cnt = Int(v[10]) << 8 | Int(v[9])
      let mv = Int(v[4]) * 16
      log("A0: state=0x\(String(format: "%02x", v[3])) adc=0x\(String(format: "%02x", v[4])) (\(mv)mV) maxSP=\(maxSP) count=\(cnt) | \(hex(v))")
    } else {
      log("VALUE \(characteristic.service?.uuid.uuidString ?? "?")/\(characteristic.uuid.uuidString) (\(v.count)B): \(hex(v))")
    }
  }
}

let probe = Probe()
probe.start()
DispatchQueue.main.asyncAfter(deadline: .now() + runSeconds) {
  log("=== probe complete ===")
  exit(0)
}
RunLoop.main.run()
#else
print("beypass-probe requires macOS CoreBluetooth.")
#endif
