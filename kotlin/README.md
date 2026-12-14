# BeyPass BLE — Kotlin / Android

This directory contains two cleanly separated layers:

- `protocol/` — pure Kotlin/JVM protocol parser (`BeyPassProtocol`, `BeyPassHeaderBatteryProbe`, domain models) with zero Android dependencies and deterministic unit tests.
- `android/` — Android `BluetoothGatt` client (`BeyPassBleClient`) wrapping `protocol/` with `StateFlow` observables, API 33+ compat, single-op GATT CCCD serialization, delayed profile re-pulls, and capped exponential-backoff reconnect.

## Run protocol tests

```bash
cd kotlin
gradle :protocol:test
```

## Integrating into an Android app

Copy `protocol/src/main/kotlin/com/outsmartchad/beypass/BeyPassProtocol.kt` and `android/src/main/kotlin/com/outsmartchad/beypass/BeyPassBleClient.kt` into your module (or include `:protocol` via Gradle composite build) and ensure your manifest / runtime flow requests:

- Android 12+ (API 31+): `BLUETOOTH_SCAN` (`neverForLocation`) and `BLUETOOTH_CONNECT`
- Android 11 and below: `ACCESS_FINE_LOCATION`
