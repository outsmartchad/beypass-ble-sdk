# Takara Tomy Beybattle Pass (`BEYBLADE_TOOL01`) BLE Protocol Specification

> Independent, clean-room reverse-engineered documentation of the Bluetooth Low Energy GATT protocol spoken by the Takara Tomy Beybattle Pass (`BX-09`). Not affiliated with or endorsed by Takara Tomy, Hasbro, or ADK Emotions. Also implemented as a 5-crate Rust workspace in [`open-beybattle-pass`](https://github.com/outsmartchad/open-beybattle-pass).

---

## 1. Discovery & GATT Topology

| Field | Value |
|---|---|
| Advertised local name | `BEYBLADE_TOOL01` |
| Vendor GATT Service UUID | `55c40000-f8eb-11ec-b939-0242ac120002` |
| Optional Battery Service / Char | `0x180F` / `0x2A19` (absent on many retail units) |
| Bonding / Pairing | **None.** Connect GATT-direct. Triggering OS bonding causes a spurious PIN dialog on iOS. |
| Power source | 2 × AAA alkaline cells (nominal 3.0 V fresh ~3.3 V, cutoff ~2.0 V) |

### Characteristic Binding Rule

Never assume discovery index `[0]` is write and `[1]` is notify. Bind characteristics strictly by GATT property bitmasks:

- **Write characteristic**: `PROPERTY_WRITE_NO_RESPONSE` or `PROPERTY_WRITE` (prefer `WRITE_NO_RESPONSE` when set; otherwise fall back to write-with-response).
- **Notify characteristic**: `PROPERTY_NOTIFY` or `PROPERTY_INDICATE`. Enable notifications via CCCD `0x2902`.

> **Android single-op rule:** Android's `BluetoothGatt` permits only **one** in-flight read/write/descriptor transaction at a time. Write the main notify CCCD first, then trigger the initial `sync()` and optional `0x2A19` read inside `onDescriptorWrite`.

---

## 2. Command & Two-Phase Pull State Machine

Outbound commands are single bytes written to the vendor write characteristic:

| Opcode | Name | Effect |
|---|---|---|
| `0x51` | `GET_HEADER` | Requests device header metadata; primes the Pass for a data dump |
| `0x74` | `GET_DATA` | Streams `0xB0..0xB7` launch ring snapshot + `0x70..0x73` latest velocity curve |
| `0x75` | `CLEAR` | **Destructive.** Clears the 50-slot launch ring buffer on the Pass |

Back-to-back writes (`0x51` immediately followed by `0x74`) drop `0x74` on real hardware. Always wait for the header reply notification before sending `0x74`:

```text
Host (iOS / Android / macOS)                        BeyBattle Pass (BEYBLADE_TOOL01)
────────────────────────────                        ────────────────────────────────
        │ ─────── write 0x51 (GET_HEADER) ────────▶ │
        │ ◀────── notify header reply ───────────── │
        │ ─────── write 0x74 (GET_DATA) ──────────▶ │
        │ ◀────── notify 0xB0..0xB6 (SP ring) ───── │
        │ ◀────── notify 0xB7 (tail + checksum) ─── │
        │ ◀────── notify 0x70..0x73 (RPM curve) ─── │
```

---

## 3. Notification Packets (Tagged by Byte `0`)

All multi-byte integers are **unsigned 16-bit little-endian (`uint16_le`)**.

### 3.1 `0xA0` — Attach / Detach Event & Live Battery ADC

Emitted spontaneously whenever a Bey is locked onto or launched off the launcher prongs. Minimum length observed: 10+ bytes.

```text
Offset:   0      1      2      3          4          5..9+
        ┌──────┬──────┬──────┬──────────┬──────────┬───────┐
Byte:   │ 0xA0 │  ..  │  ..  │  state   │ bat_adc  │  ...  │
        └──────┴──────┴──────┴──────────┴──────────┴───────┘
                                  │          │
             (state & 0x0F) == 0x04: attached │ bat_adc * 16 = mV
             (state & 0x0F) == 0x00: released │ valid: 106..212 (1.70V..3.39V)
```

- **Release edge detection**: a launch occurred when `(prevState & 0x0F) == 0x04` transitions to `(currState & 0x0F) == 0x00`.
- **Delayed profile re-pull**: the Pass writes the new launch's `0x70..0x73` curve *after* the launcher spool winds down. A pull immediately on the release edge often returns the *previous* launch's curve. Issue follow-up `sync()` calls at **`+1.8 s`** and **`+4.3 s`** after the release edge.
- **Battery ADC (`offset 4`)**: undocumented 8-bit voltage reading at **`16 mV / LSB`**, calibrated on two hardware reference points:
  - `0xC9` (`201 × 16 = 3216 mV`) → `86%`
  - `0xC1` (`193 × 16 = 3088 mV`) → `77%`
  - Linear alkaline curve: `pct = clamp(((mV - 2000) * 100) / 1400, 0, 100)`.

### 3.2 `0xB0..0xB7` — 50-Slot Launch Ring Snapshot

Each packet is 17 bytes (`1` header byte + `16` payload bytes = up to `8` `uint16_le` slots):

| Packet | Offsets `1..16` |
|---|---|
| `0xB0` | Slots `1..8` (oldest → newer) |
| `0xB1` | Slots `9..16` |
| `0xB2` | Slots `17..24` |
| `0xB3` | Slots `25..32` |
| `0xB4` | Slots `33..40` |
| `0xB5` | Slots `41..48` |
| `0xB6` | `[1..2]` slot 49, `[3..4]` slot 50, `[5..6]` reserved, `[7..8]` `maxSP`, `[9..10]` `shootCount`, `[11..12]` `filled` (`0..50`) |
| `0xB7` | `[16]` checksum = `(sum of bytes [1..16] across 0xB0..0xB6) & 0xFF` |

Slot addressing for 1-based slot `k` (`1 <= k <= min(filled, 50)`):

```text
packet_header = ((k - 1) >> 3) + 0xB0
byte_offset   = ((k - 1) & 7) * 2 + 1
sp            = u16le(packet[packet_header], byte_offset)
```

> **Completeness gate:** Never emit a snapshot unless every slot `1..filled` has its backing packet present with full bytes. A partial BLE burst during a disconnect would otherwise blank out UI history. Treat `0xB7[16]` checksum mismatch as a diagnostic flag rather than dropping valid snapshots across firmware revisions.

> **Detecting new launches:** `shootCount` is a monotonic hardware counter that continues incrementing even after the 50-slot ring fills up. Track `shootCount` deltas after the initial baseline snapshot rather than watching ring length. If multiple user accounts share one physical Pass, store any import watermark **per account**, never device-wide.

### 3.3 `0x70..0x73` — Launch Velocity Curve (RPM vs. Time)

Four 17-byte packets delivering **32 `uint16_le` channels** (`offsets 1, 3, 5, ..., 15` per packet) describing the most recent launch from initial ripcord/string engagement through peak speed and spool spin-down.

**Critical physics detail:** Each channel value `nRefs` is **NOT** RPM — it is a **period**, counting `8 µs` hardware timer ticks for **one** launcher rotation:

```text
dt_ms(i)  = nRefs(i) * 8e-6 * 1000  = nRefs(i) / 125.0
rpm(i)    = 60 / (nRefs(i) * 8e-6)  = 7_500_000 / nRefs(i)
t_ms(k)   = sum_{i=0..k} dt_ms(i)
```

- Channels with `nRefs == 0` denote unused/overflow tail slots and are skipped.
- Values whose reciprocal falls outside `1..32767` are rejected as noise.
- Because each sample represents one physical rotation, the X-axis timestamps `t_ms(k)` are **non-uniformly spaced** — plot against `elapsedMs`, not channel index!

---

## 4. Field Notes & Idle Radio Behaviour

- The Pass aggressively shuts down its BLE radio between launches to preserve its AAA batteries. An unexpected disconnect while idle is **normal hardware behaviour**.
- Sending a benign keep-alive every ~8 s (`readRSSI` alternating with optional `0x2A19` read) significantly extends active session lifetime without waking the launcher motor sensor.
- On Android, combine keep-alive with a capped exponential-backoff reconnect (`2 s → 4 s → 8 s → 16 s → 32 s`, max 5 tries) so transient drops recover invisibly without draining the phone battery once the player turns the Pass off.
