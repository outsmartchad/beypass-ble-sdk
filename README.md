# beypass-ble-sdk

Native **Swift** (iOS / macOS) and **Kotlin** (JVM / Android) Bluetooth Low Energy SDK, velocity-curve parser, macOS hardware probe CLI, and byte-level GATT protocol specification for the **Takara Tomy Beybattle Pass** (`BX-09`, advertised as `BEYBLADE_TOOL01`).

Looking for the **Rust** reverse-engineering workspace, local SQLite archive, and cross-platform CLI (`beypass`)? See **[`open-beybattle-pass`](https://github.com/outsmartchad/open-beybattle-pass)**.

Extracted from production hardware code powering **[321GoShoot](https://outsmartchad.com/writing/2026-12-14-architecture-for-thirty-thousand-players)** across 30,000+ Beyblade X players — completely standalone with zero backend, cloud, or app-specific dependencies.

> **Disclaimer:** Independent open-source reverse-engineering project for interoperability and telemetry analysis. Not affiliated with or endorsed by Takara Tomy, Hasbro, or ADK Emotions.

---

## What's Inside

| Path | Description |
|---|---|
| `Sources/BeyPassBLE/` | Swift Package (`BeyPassProtocol`, `BeyPassModels`, `BeyPassClient` over CoreBluetooth) |
| `Sources/beypass-probe/` | Standalone macOS CLI (`swift run beypass-probe`) that dumps live GATT services, raw hex notifications, decoded snapshots, RPM curves, and battery ADC |
| `Tests/BeyPassBLETests/` | Deterministic Swift `XCTest` suite covering every packet type and math equation |
| `kotlin/protocol/` | Pure Kotlin/JVM byte-identical parser (`BeyPassProtocol`, `BeyPassHeaderBatteryProbe`) + unit tests |
| `kotlin/android/` | Android `BluetoothGatt` client (`BeyPassBleClient`) with `StateFlow`, API 33+ compat, single-op CCCD chaining, delayed profile re-pulls, and exponential-backoff reconnect |
| `docs/PROTOCOL.md` | Full GATT UUIDs, command state machine, byte offsets, `7_500_000 / nRefs` reciprocal period physics, and `0xA0[4]` battery ADC calibration |

---

## Quick Start

### Swift Package Manager (iOS 16+ / macOS 13+)

Add `beypass-ble-sdk` via SwiftPM:

```swift
dependencies: [
  .package(url: "https://github.com/outsmartchad/beypass-ble-sdk.git", from: "0.1.0")
]
```

Use the pure protocol decoder anywhere, or connect directly with `BeyPassClient`:

```swift
import BeyPassBLE

@MainActor
let client = BeyPassClient()
client.onNewLaunch = { snapshot in
  print("Launch #\(snapshot.shootCount): \(snapshot.latestSP) SP (max \(snapshot.maxSP))")
}
client.onProfileDecoded = { profile in
  print("Peak \(profile.peakRPM) RPM across \(profile.points.count) rotations (\(Int(profile.totalDurationMs)) ms)")
}
client.startScan()
```

### Run the macOS Hardware Probe

Turn on your Beybattle Pass and run:

```bash
swift run beypass-probe
```

Type `h` (`GET_HEADER`), `d` (`GET_DATA`), `s` (two-phase sync), or `r` (`readRSSI`) while watching live hex frames and decoded telemetry.

### Run Tests

```bash
# Swift
swift test

# Kotlin (JVM protocol parser)
cd kotlin && gradle :protocol:test
```

---

## Protocol Highlights

- **No OS bonding:** connects GATT-direct to service `55c40000-f8eb-11ec-b939-0242ac120002` (avoids the spurious iOS pairing PIN dialog).
- **Two-phase pull:** `0x51` (`GET_HEADER`) → wait for reply → `0x74` (`GET_DATA`).
- **True RPM physics:** `0x70..0x73` delivers 32 `uint16_le` rotation periods (`nRefs` in `8 µs` ticks), decoded as `rpm = 7_500_000 / nRefs` and cumulative non-uniform `elapsedMs += nRefs / 125.0`.
- **Live battery telemetry without `0x2A19`:** reads the undocumented `0xA0` offset-4 8-bit ADC (`16 mV / LSB`, two-point calibrated to 2×AAA alkaline voltage `2.00–3.40 V`), with automatic fallback to `0x2A19` and a 5-hit stable voltage probe on `GET_HEADER` replies.

Read the full byte maps in [docs/PROTOCOL.md](docs/PROTOCOL.md).

---

## Related Open-Source Releases

- **[open-beybattle-pass](https://github.com/outsmartchad/open-beybattle-pass)** — Pure-Rust reverse-engineering workspace (`beypass-protocol`, `beypass-analysis`, `beypass-link`, `beypass-store`, `beypass-cli`) for syncing, archiving to SQLite, and plotting live RPM curves locally.
- **[beyblade-x-open-dataset](https://github.com/outsmartchad/beyblade-x-open-dataset)** — Open, schema-validated Beyblade X (`BX / UX / CX`) parts & releases dataset in EN, Cantonese, Traditional Chinese, and Japanese.
- **[swift-kotlin-wire](https://github.com/outsmartchad/swift-kotlin-wire)** — Single-source Swift ↔ Kotlin ↔ TypeScript wire-contract codegen & compile-time 7-language `L.swift` / `strings.xml` localization toolkit.
- **Engineering deep-dive** — [Architecture for Thirty Thousand Players](https://outsmartchad.com/writing/2026-12-14-architecture-for-thirty-thousand-players).

## License

MIT — see [LICENSE](LICENSE).
