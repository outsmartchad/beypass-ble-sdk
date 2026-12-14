package com.outsmartchad.beypass

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.UUID

enum class BeyPassConnectionState {
    IDLE,
    SCANNING,
    CONNECTING,
    CONNECTED,
    BLUETOOTH_OFF,
    FAILED,
}

/**
 * Android BluetoothGatt client for the Takara Tomy BeyBattle Pass (`BEYBLADE_TOOL01`).
 *
 * Key Android BLE behaviours encoded here from real-world hardware testing:
 * 1. GATT-direct without OS bonding (bonding triggers an invalid PIN dialog).
 * 2. Bind write/notify characteristics by GATT property flags, never discovery index.
 * 3. Strictly serialize Android's single-in-flight GATT queue: write the main notify CCCD
 *    first, then chain `sync()`, polling, keep-alive, and optional `0x2A19` read inside
 *    `onDescriptorWrite`.
 * 4. Two-phase pull (`0x51` GET_HEADER -> wait for reply -> `0x74` GET_DATA) plus delayed
 *    profile re-pulls at `+1.8s` and `+4.3s` after a release edge (`0xA0` `0x_4 -> 0x_0`).
 * 5. Capped exponential-backoff auto-reconnect (`2s, 4s, 8s, 16s, 32s`) when the Pass
 *    drops an idle link to conserve its 2xAAA cells.
 *
 * Callers must hold runtime `BLUETOOTH_SCAN` / `BLUETOOTH_CONNECT` (API 31+) or
 * `ACCESS_FINE_LOCATION` (API <= 30) permissions before invoking [startScan].
 */
@SuppressLint("MissingPermission")
class BeyPassBleClient(appContext: Context) {

    companion object {
        private const val PROFILE_REPULL_EARLY_MS = 1800L
        private const val PROFILE_REPULL_LATE_MS = 4300L
        private const val POLL_INTERVAL_MS = 2000L
        private const val KEEP_ALIVE_INTERVAL_MS = 8000L
        private const val STALE_PULL_RESET_MS = 2500L
        private const val MAX_RECONNECT_ATTEMPTS = 5
        private const val RECONNECT_BASE_DELAY_MS = 2000L
    }

    private val _state = MutableStateFlow(BeyPassConnectionState.IDLE)
    val state: StateFlow<BeyPassConnectionState> = _state.asStateFlow()

    private val _snapshot = MutableStateFlow<BeyPassSnapshot?>(null)
    val snapshot: StateFlow<BeyPassSnapshot?> = _snapshot.asStateFlow()

    private val _latestSP = MutableStateFlow(0)
    val latestSP: StateFlow<Int> = _latestSP.asStateFlow()

    private val _batteryPercent = MutableStateFlow<Int?>(null)
    val batteryPercent: StateFlow<Int?> = _batteryPercent.asStateFlow()

    private val _isBeyAttached = MutableStateFlow<Boolean?>(null)
    val isBeyAttached: StateFlow<Boolean?> = _isBeyAttached.asStateFlow()

    private val _launchProfile = MutableStateFlow<BeyPassLaunchProfile?>(null)
    val launchProfile: StateFlow<BeyPassLaunchProfile?> = _launchProfile.asStateFlow()

    private val _launchTick = MutableStateFlow(0)
    val launchTick: StateFlow<Int> = _launchTick.asStateFlow()

    private val _launchProfileTick = MutableStateFlow(0)
    val launchProfileTick: StateFlow<Int> = _launchProfileTick.asStateFlow()

    private val _debugLog = MutableStateFlow<List<String>>(emptyList())
    val debugLog: StateFlow<List<String>> = _debugLog.asStateFlow()

    private val context = appContext.applicationContext
    private val manager = context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
    private val handler = Handler(Looper.getMainLooper())

    private var gatt: BluetoothGatt? = null
    private var lastDevice: BluetoothDevice? = null
    private var writeChar: BluetoothGattCharacteristic? = null
    private var notifyChar: BluetoothGattCharacteristic? = null
    private var batteryChar: BluetoothGattCharacteristic? = null
    private var writeType = BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE

    private var scanning = false
    private var polling = false
    private var keepAlive = false
    private var keepAliveFlip = false
    private var intentionalDisconnect = false
    private var reconnectAttempts = 0

    private var awaitingHeaderReply = false
    private var pullStartedAtMs = 0L
    private val listPackets = HashMap<Int, ByteArray>()
    private val profilePackets = HashMap<Int, ByteArray>()
    private var lastAttachByte: Int? = null
    private var lastObservedShootCount: Int? = null
    private val headerBatteryProbe = BeyPassHeaderBatteryProbe()

    private val pollRunnable = object : Runnable {
        override fun run() {
            if (!polling) return
            if (gatt != null && writeChar != null) sync()
            handler.postDelayed(this, POLL_INTERVAL_MS)
        }
    }

    private val keepAliveRunnable = object : Runnable {
        override fun run() {
            if (!keepAlive) return
            val g = gatt
            if (g != null) {
                keepAliveFlip = !keepAliveFlip
                val bat = batteryChar
                if (keepAliveFlip && bat != null) {
                    runCatching { g.readCharacteristic(bat) }
                } else {
                    runCatching { g.readRemoteRssi() }
                }
            }
            handler.postDelayed(this, KEEP_ALIVE_INTERVAL_MS)
        }
    }

    private val profileRepullEarly = Runnable { sync() }
    private val profileRepullLate = Runnable { sync() }

    private val reconnectRunnable = Runnable {
        if (intentionalDisconnect) return@Runnable
        val g = gatt
        val reconnected = g != null && runCatching { g.connect() }.getOrDefault(false)
        if (!reconnected) {
            runCatching { g?.close() }
            gatt = null
            val dev = lastDevice
            if (dev != null) connectDevice(dev) else _state.value = BeyPassConnectionState.FAILED
        }
    }

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            val name = result.scanRecord?.deviceName ?: result.device?.name
            if (name != BeyPassConstants.DEVICE_NAME) return
            stopScan()
            log("found $name (RSSI ${result.rssi}) -> connecting")
            connectDevice(result.device)
        }

        override fun onScanFailed(errorCode: Int) {
            scanning = false
            log("scan failed: $errorCode")
            _state.value = BeyPassConnectionState.FAILED
        }
    }

    fun startScan() {
        val adapter = manager?.adapter
        if (adapter == null || !adapter.isEnabled) {
            _state.value = BeyPassConnectionState.BLUETOOTH_OFF
            return
        }
        val scanner = adapter.bluetoothLeScanner ?: run {
            _state.value = BeyPassConnectionState.FAILED
            return
        }
        disconnect(resetState = false)
        intentionalDisconnect = false
        reconnectAttempts = 0
        _state.value = BeyPassConnectionState.SCANNING
        scanning = true
        val filters = listOf(
            ScanFilter.Builder().setDeviceName(BeyPassConstants.DEVICE_NAME).build()
        )
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            .build()
        scanner.startScan(filters, settings, scanCallback)
        log("scanning for ${BeyPassConstants.DEVICE_NAME}")
    }

    fun stopScan() {
        if (!scanning) return
        scanning = false
        runCatching { manager?.adapter?.bluetoothLeScanner?.stopScan(scanCallback) }
        if (_state.value == BeyPassConnectionState.SCANNING) {
            _state.value = BeyPassConnectionState.IDLE
        }
    }

    fun disconnect(resetState: Boolean = true) {
        intentionalDisconnect = true
        stopScan()
        stopPolling()
        stopKeepAlive()
        cancelReconnect()
        cancelProfileRepulls()
        awaitingHeaderReply = false
        listPackets.clear()
        profilePackets.clear()
        headerBatteryProbe.resetCandidates()
        writeChar = null
        notifyChar = null
        batteryChar = null
        lastAttachByte = null
        lastObservedShootCount = null
        runCatching { gatt?.disconnect() }
        runCatching { gatt?.close() }
        gatt = null
        if (resetState) {
            _state.value = BeyPassConnectionState.IDLE
            _isBeyAttached.value = null
            _batteryPercent.value = null
        }
    }

    /** Trigger a two-phase snapshot + velocity-curve pull (`0x51` -> wait reply -> `0x74`). */
    fun sync() {
        val now = System.currentTimeMillis()
        if (awaitingHeaderReply && now - pullStartedAtMs < STALE_PULL_RESET_MS) return
        listPackets.clear()
        profilePackets.clear()
        awaitingHeaderReply = true
        pullStartedAtMs = now
        sendCommand(BeyPassConstants.CMD_GET_HEADER)
    }

    /** Destructively clear the 50-slot launch ring buffer stored on the Pass (`0x75`). */
    fun clearPassHistory() {
        sendCommand(BeyPassConstants.CMD_CLEAR)
        handler.postDelayed({ sync() }, 350L)
    }

    private fun connectDevice(device: BluetoothDevice) {
        lastDevice = device
        _state.value = BeyPassConnectionState.CONNECTING
        gatt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            device.connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
        } else {
            device.connectGatt(context, false, gattCallback)
        }
    }

    private fun sendCommand(cmd: Int) {
        val g = gatt ?: return
        val w = writeChar ?: return
        val payload = byteArrayOf(cmd.toByte())
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            g.writeCharacteristic(w, payload, writeType)
        } else {
            @Suppress("DEPRECATION")
            w.writeType = writeType
            @Suppress("DEPRECATION")
            w.value = payload
            @Suppress("DEPRECATION")
            g.writeCharacteristic(w)
        }
    }

    private fun startPolling() {
        if (polling) return
        polling = true
        handler.postDelayed(pollRunnable, POLL_INTERVAL_MS)
    }

    private fun stopPolling() {
        polling = false
        handler.removeCallbacks(pollRunnable)
    }

    private fun startKeepAlive() {
        if (keepAlive) return
        keepAlive = true
        handler.postDelayed(keepAliveRunnable, KEEP_ALIVE_INTERVAL_MS)
    }

    private fun stopKeepAlive() {
        keepAlive = false
        handler.removeCallbacks(keepAliveRunnable)
    }

    private fun scheduleReconnect() {
        cancelReconnect()
        if (reconnectAttempts >= MAX_RECONNECT_ATTEMPTS) {
            log("reconnect exhausted after $reconnectAttempts attempts")
            runCatching { gatt?.close() }
            gatt = null
            _state.value = BeyPassConnectionState.FAILED
            return
        }
        val attempt = reconnectAttempts + 1
        reconnectAttempts = attempt
        val delayMs = RECONNECT_BASE_DELAY_MS shl (attempt - 1)
        _state.value = BeyPassConnectionState.CONNECTING
        log("reconnect attempt $attempt in ${delayMs}ms")
        handler.postDelayed(reconnectRunnable, delayMs)
    }

    private fun cancelReconnect() = handler.removeCallbacks(reconnectRunnable)

    private fun cancelProfileRepulls() {
        handler.removeCallbacks(profileRepullEarly)
        handler.removeCallbacks(profileRepullLate)
    }

    private val gattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            when (newState) {
                BluetoothProfile.STATE_CONNECTED -> {
                    cancelReconnect()
                    reconnectAttempts = 0
                    log("connected -> discovering services")
                    g.discoverServices()
                }
                BluetoothProfile.STATE_DISCONNECTED -> {
                    stopPolling()
                    stopKeepAlive()
                    cancelProfileRepulls()
                    awaitingHeaderReply = false
                    listPackets.clear()
                    profilePackets.clear()
                    pullStartedAtMs = 0L
                    headerBatteryProbe.resetCandidates()
                    writeChar = null
                    notifyChar = null
                    batteryChar = null

                    if (intentionalDisconnect) {
                        runCatching { g.close() }
                        gatt = null
                        if (_state.value == BeyPassConnectionState.CONNECTED) {
                            _state.value = BeyPassConnectionState.IDLE
                        }
                        return
                    }
                    log("link dropped (status=$status) -> scheduling reconnect")
                    scheduleReconnect()
                }
            }
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            val main = g.getService(BeyPassConstants.MAIN_SERVICE_UUID) ?: g.services.firstOrNull { s ->
                val u = s.uuid.toString().lowercase()
                !(u.startsWith("00001800") || u.startsWith("00001801") ||
                    u.startsWith("0000180a") || u.startsWith("0000180f"))
            }
            if (main == null || main.characteristics.size < 2) {
                log("main service not found")
                _state.value = BeyPassConnectionState.FAILED
                return
            }

            val notify = main.characteristics.firstOrNull {
                (it.properties and (BluetoothGattCharacteristic.PROPERTY_NOTIFY or
                    BluetoothGattCharacteristic.PROPERTY_INDICATE)) != 0
            }
            val write = main.characteristics.firstOrNull {
                (it.properties and (BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE or
                    BluetoothGattCharacteristic.PROPERTY_WRITE)) != 0
            }
            if (notify == null || write == null) {
                log("missing write/notify characteristic")
                _state.value = BeyPassConnectionState.FAILED
                return
            }

            notifyChar = notify
            writeChar = write
            writeType = if ((write.properties and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE) != 0) {
                BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
            } else {
                BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
            }

            batteryChar = g.getService(BeyPassConstants.BATTERY_SERVICE_UUID)
                ?.getCharacteristic(BeyPassConstants.BATTERY_CHARACTERISTIC_UUID)
                ?: g.services.asSequence()
                    .flatMap { it.characteristics.asSequence() }
                    .firstOrNull {
                        it.uuid == BeyPassConstants.BATTERY_CHARACTERISTIC_UUID &&
                            it != write && it != notify
                    }

            _state.value = BeyPassConnectionState.CONNECTED
            log("bound write=${write.uuid} notify=${notify.uuid}")
            enableNotify(g, notify)
        }

        override fun onDescriptorWrite(
            g: BluetoothGatt,
            descriptor: BluetoothGattDescriptor,
            status: Int,
        ) {
            if (descriptor.characteristic?.uuid == notifyChar?.uuid) {
                sync()
                startPolling()
                startKeepAlive()
                batteryChar?.let { g.readCharacteristic(it) }
            }
        }

        @Deprecated("Deprecated in Java")
        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic) {
            @Suppress("DEPRECATION")
            handleValue(c, c.value ?: return)
        }

        override fun onCharacteristicChanged(
            g: BluetoothGatt,
            c: BluetoothGattCharacteristic,
            value: ByteArray,
        ) = handleValue(c, value)

        @Deprecated("Deprecated in Java")
        override fun onCharacteristicRead(
            g: BluetoothGatt,
            c: BluetoothGattCharacteristic,
            status: Int,
        ) {
            @Suppress("DEPRECATION")
            handleValue(c, c.value ?: return)
        }

        override fun onCharacteristicRead(
            g: BluetoothGatt,
            c: BluetoothGattCharacteristic,
            value: ByteArray,
            status: Int,
        ) = handleValue(c, value)
    }

    private fun enableNotify(g: BluetoothGatt, c: BluetoothGattCharacteristic) {
        g.setCharacteristicNotification(c, true)
        val cccd = c.getDescriptor(BeyPassConstants.CCCD_UUID) ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            g.writeDescriptor(cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
        } else {
            @Suppress("DEPRECATION")
            cccd.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            @Suppress("DEPRECATION")
            g.writeDescriptor(cccd)
        }
    }

    private fun handleValue(c: BluetoothGattCharacteristic, value: ByteArray) {
        if (c.uuid == BeyPassConstants.BATTERY_CHARACTERISTIC_UUID) {
            if (value.isNotEmpty()) {
                _batteryPercent.value = (value[0].toInt() and 0xFF).coerceIn(0, 100)
            }
            return
        }
        if (value.isEmpty()) return

        when (val header = value[0].toInt() and 0xFF) {
            BeyPassConstants.HDR_ATTACH_DETACH -> {
                val ev = BeyPassProtocol.parseAttachDetach(value) ?: return
                _isBeyAttached.value = ev.isAttached
                ev.batteryPercent?.let { _batteryPercent.value = it }
                if (BeyPassProtocol.isReleaseTransition(lastAttachByte, ev.rawStateByte)) {
                    log("release edge -> pulling snapshot + delayed profile re-pulls")
                    sync()
                    cancelProfileRepulls()
                    handler.postDelayed(profileRepullEarly, PROFILE_REPULL_EARLY_MS)
                    handler.postDelayed(profileRepullLate, PROFILE_REPULL_LATE_MS)
                }
                lastAttachByte = ev.rawStateByte
            }

            in BeyPassConstants.HDR_LIST_FIRST..BeyPassConstants.HDR_LIST_LAST -> {
                listPackets[header] = value.copyOf()
            }

            BeyPassConstants.HDR_CHECKSUM -> {
                listPackets[header] = value.copyOf()
                val snap = BeyPassProtocol.parseSnapshot(listPackets) ?: return
                if (!snap.checksumMatched) log("diagnostic: 0xB7 checksum mismatch")
                _snapshot.value = snap
                if (snap.latestSP > 0) _latestSP.value = snap.latestSP
                val prev = lastObservedShootCount
                lastObservedShootCount = snap.shootCount
                if (prev != null && snap.shootCount > prev) {
                    _launchTick.value = _launchTick.value + 1
                    log("new launch detected (#${snap.shootCount}, latest=${snap.latestSP} SP)")
                }
            }

            in BeyPassConstants.HDR_PROFILE_FIRST..BeyPassConstants.HDR_PROFILE_LAST -> {
                profilePackets[header] = value.copyOf()
                if (header == BeyPassConstants.HDR_PROFILE_LAST) {
                    BeyPassProtocol.parseProfile(profilePackets)?.let { profile ->
                        _launchProfile.value = profile
                        _launchProfileTick.value = _launchProfileTick.value + 1
                        log("profile decoded: ${profile.points.size} pts, peak ${profile.peakRPM} RPM")
                    }
                }
            }

            else -> {
                if (awaitingHeaderReply) {
                    awaitingHeaderReply = false
                    if (_batteryPercent.value == null) {
                        headerBatteryProbe.ingest(value)?.let { _batteryPercent.value = it }
                    }
                    sendCommand(BeyPassConstants.CMD_GET_DATA)
                }
            }
        }
    }

    private fun log(message: String) {
        _debugLog.value = (_debugLog.value + message).takeLast(80)
    }
}
