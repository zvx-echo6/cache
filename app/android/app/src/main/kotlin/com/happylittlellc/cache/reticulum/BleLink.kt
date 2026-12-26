// Adapted from Prns v0.3.8-hotfix.1 personal-hopspot/mobile/android/BleLink.kt (MIT OR Apache-2.0).
// Cache changes: per-session injectable bridge, API-28/GATT fallback, worker naming. Wire behavior remains Prns's.
package com.happylittlellc.cache.reticulum

import android.annotation.SuppressLint
import android.annotation.TargetApi
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.ParcelUuid
import android.os.SystemClock
import android.util.Log
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.atomic.AtomicInteger

@TargetApi(Build.VERSION_CODES.P)
@SuppressLint("MissingPermission")
@Suppress("PropertyName")
class BleLink(
    private val context: Context,
    private val NativeBridge: BleBridge,
    private val nowMillis: () -> Long = SystemClock::elapsedRealtime,
    private val openGatt: (BluetoothDevice, BluetoothGattCallback) -> BluetoothGatt? = { device, callback ->
        device.connectGatt(context, false, callback, BluetoothDevice.TRANSPORT_LE)
    },
) {
    private val bluetoothManager =
        context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
    private val adapter: BluetoothAdapter? = bluetoothManager?.adapter
    private val peerCapacity = NativeBridge.nativeBlePeerCapacity().coerceAtLeast(1)
    private val deviceCacheCapacity = 2 * peerCapacity

    @Volatile
    private var scanner: BluetoothLeScanner? = null

    @Volatile
    private var advertiser: BluetoothLeAdvertiser? = null

    private val scanStarts = BleStartRetry(10_000L)
    private val advertisingStarts = BleStartRetry(1_000L)
    private var scanCallback: ScanCallback? = null
    private var advertiseCallback: AdvertiseCallback? = null

    @Volatile
    private var gattServer: BluetoothGattServer? = null

    @Volatile
    private var controlChar: BluetoothGattCharacteristic? = null

    @Volatile
    private var dataChar: BluetoothGattCharacteristic? = null

    @Volatile
    private var columbaRxChar: BluetoothGattCharacteristic? = null

    @Volatile
    private var columbaTxChar: BluetoothGattCharacteristic? = null

    @Volatile
    private var columbaIdentityChar: BluetoothGattCharacteristic? = null

    @Volatile
    private var l2capServer: BluetoothServerSocket? = null

    @Volatile
    private var running = false

    @Volatile
    private var radioActive = false

    @Volatile
    private var advertisingWanted = false

    /** cache: group-only-links. The advert bytes (from Rust) the current advertisement was started with. */
    private var advertisedBytes: ByteArray? = null

    @Volatile
    private var scanningWanted = false

    private val nextConnId = AtomicInteger(1)
    private val links = ConcurrentHashMap<Int, LinkState>()
    private val inboundByAddr = ConcurrentHashMap<String, Int>()
    // The ATT MTU each physical connection negotiated (onMtuChanged, either role); sizes the GATT fragments Rust sends. Replayed once
    // the link is up, dropped with the link.
    private val attMtuByAddr = ConcurrentHashMap<String, Int>()
    private val columbaSubscribedCentrals = ConcurrentHashMap<String, BluetoothDevice>()
    private val devices = ConcurrentHashMap<String, BluetoothDevice>()
    private val workers = CopyOnWriteArraySet<Thread>()
    private val radioWorkers = CopyOnWriteArraySet<Thread>()
    private val linkWorkers = ConcurrentHashMap<Int, CopyOnWriteArraySet<Thread>>()
    private val l2capOpening = ConcurrentHashMap.newKeySet<Int>()

    private enum class BlePeerProtocol {
        Native,
        Columba,
    }

    private enum class OutboundAdmission {
        Accepted,
        Busy,
        Terminal,
    }

    private enum class ClientConnectionAdmission {
        Connected,
        Duplicate,
        Expired,
        Retired,
    }

    private class LinkState(
        val connId: Int,
        val address: String,
        val dialed: Boolean,
        @Volatile var peerProtocol: BlePeerProtocol,
    ) {
        val gattState = GattState()

        @Volatile
        var central: BluetoothDevice? = null

        @Volatile
        var clientGatt: BluetoothGatt? = null

        // Connection-priority bookkeeping (see noteDataTraffic): bytes seen in the current burst, when data last moved, and
        // whether CONNECTION_PRIORITY_HIGH is currently requested.
        @Volatile
        var burstBytes = 0

        @Volatile
        var lastDataAtMillis = 0L

        @Volatile
        var priorityHigh = false

        private var clientRetired = false
        private var clientConnected = false
        private var clientRequestedAtMillis: Long? = null

        @Synchronized fun beginClientRequest(nowMillis: Long) {
            check(!clientRetired && clientRequestedAtMillis == null)
            clientRequestedAtMillis = nowMillis
        }

        @Synchronized fun claimClientGatt(gatt: BluetoothGatt): Boolean {
            if (clientRetired) return false
            if (clientGatt == null) clientGatt = gatt
            return clientGatt === gatt
        }

        @Synchronized fun expireInitialConnection(nowMillis: Long, timeoutMillis: Long): Boolean {
            val requestedAt = clientRequestedAtMillis ?: return false
            if (clientRetired || clientConnected || nowMillis - requestedAt < timeoutMillis) return false
            clientRetired = true
            return true
        }

        @Synchronized fun connectClientOnce(gatt: BluetoothGatt, nowMillis: Long): ClientConnectionAdmission {
            if (!claimClientGatt(gatt)) return ClientConnectionAdmission.Retired
            if (clientConnected) return ClientConnectionAdmission.Duplicate
            if (expireInitialConnection(nowMillis, CLIENT_CONNECT_TIMEOUT_MS)) return ClientConnectionAdmission.Expired
            if (clientRequestedAtMillis == null || !gattState.beginStartup(nowMillis)) return ClientConnectionAdmission.Retired
            clientConnected = true
            return ClientConnectionAdmission.Connected
        }

        @Synchronized fun retireClientGatt(): BluetoothGatt? {
            clientRetired = true
            return clientGatt.also { clientGatt = null }
        }

        @Volatile
        var clientControl: BluetoothGattCharacteristic? = null

        @Volatile
        var clientData: BluetoothGattCharacteristic? = null

        @Volatile
        var clientColumbaTx: BluetoothGattCharacteristic? = null

        @Volatile
        var peerIdentity: ByteArray? = null

        @Volatile
        var l2capSocket: BluetoothSocket? = null

        @Volatile
        var openingL2capSocket: BluetoothSocket? = null

        fun beginGattOperation(operation: PendingGattOperation): Boolean =
            gattState.begin(operation)

        fun completeGattOperation(kind: GattOperationKind, characteristic: UUID? = null): Boolean =
            gattState.complete(kind, characteristic)

        fun cancelGattOperation(operation: PendingGattOperation) = gattState.cancel(operation)
    }

    private fun newScanCallback(attempt: BleStartRetry.Attempt) = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            if (!running || !radioActive || !scanningWanted || !scanStarts.owns(attempt)) {
                return
            }
            val device = result.device
            if (!rememberDevice(device)) {
                Log.w(TAG, "sighting cache full; ignored ${device.address}")
                return
            }
            val octets = parseMac(device.address) ?: return
            // cache: group-only-links. Rust reads the raw scan record (main advert and, when the stack merged it, the scan
            // response) and queues the sighting only if it shows a code of one of our circles, or is a Nearby sighting that
            // Rust accepts; nothing is dialled otherwise. The address tie-break is passed along: it gates a circle sighting,
            // while a Nearby sighting is decided by the markers (the lower one dials).
            val record = result.scanRecord?.bytes ?: return
            val direct = ByteBuffer.allocateDirect(6)
            direct.put(octets)
            val recordBuffer = CircleAdvert.recordBuffer(record)
            NativeBridge.nativeBleSightingRecord(direct, result.rssi, recordBuffer, recordBuffer.remaining(), shouldDial(octets))
        }

        override fun onScanFailed(errorCode: Int) {
            scanFailed(attempt, this, errorCode)
        }
    }

    private fun newAdvertiseCallback(attempt: BleStartRetry.Attempt) = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings) {
            if (advertisingStarts.started(attempt)) {
                Log.i(TAG, "advertising circle codes mode=${settingsInEffect.mode}")
            }
        }

        override fun onStartFailure(errorCode: Int) {
            advertiseFailed(attempt, this, errorCode)
        }
    }

    private val gattServerCallback = object : BluetoothGattServerCallback() {
        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                rememberDevice(device)
                return
            }
            if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                val connId = inboundByAddr[device.address] ?: return
                Log.i(TAG, "listener[$connId] ${device.address} disconnected")
                closeLink(connId)
            }
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
            attMtuByAddr[device.address] = mtu
            inboundByAddr[device.address]?.let { reportAttMtu(it, device.address) }
        }

        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            Log.i(TAG, "server service added status=$status")
            val adapter = adapter ?: return
            if (running && radioActive && advertisingWanted) {
                startAdvertise(adapter)
            }
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            characteristic: BluetoothGattCharacteristic,
        ) {
            if (!running || !radioActive) {
                return
            }
            when (characteristic.uuid) {
                COLUMBA_IDENTITY -> {
                    val identity = localBleIdentity()
                    if (identity != null) {
                        Log.i(TAG, "columba identity read ${device.address}")
                        gattServer?.sendResponse(
                            device,
                            requestId,
                            BluetoothGatt.GATT_SUCCESS,
                            offset,
                            identity,
                        )
                    } else {
                        Log.w(TAG, "columba identity read before local identity was ready")
                        gattServer?.sendResponse(
                            device,
                            requestId,
                            BluetoothGatt.GATT_FAILURE,
                            offset,
                            null,
                        )
                    }
                }
                COLUMBA_TX -> {
                    gattServer?.sendResponse(
                        device,
                        requestId,
                        BluetoothGatt.GATT_SUCCESS,
                        offset,
                        ByteArray(0),
                    )
                }
                else -> {
                    gattServer?.sendResponse(
                        device,
                        requestId,
                        BluetoothGatt.GATT_FAILURE,
                        offset,
                        null,
                    )
                }
            }
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray,
        ) {
            if (!running || !radioActive) {
                return
            }
            val admission = when (characteristic.uuid) {
                NATIVE_CONTROL,
                NATIVE_DATA,
                -> inboundByAddr[device.address]?.let { connId ->
                    deliverGattInbound(
                        connId,
                        characteristic.uuid == NATIVE_DATA,
                        value,
                    )
                } ?: NativeBridge.BLE_INGRESS_CLOSED
                COLUMBA_RX -> handleColumbaRxWrite(device, value)
                else -> {
                    Log.w(TAG, "server write to unknown characteristic ${characteristic.uuid}")
                    NativeBridge.BLE_INGRESS_CLOSED
                }
            }
            if (responseNeeded) {
                val status = when (admission) {
                    NativeBridge.BLE_INGRESS_ACCEPTED -> BluetoothGatt.GATT_SUCCESS
                    NativeBridge.BLE_INGRESS_FULL -> ATT_INSUFFICIENT_RESOURCES
                    else -> BluetoothGatt.GATT_FAILURE
                }
                gattServer?.sendResponse(device, requestId, status, offset, null)
            }
            if (admission == NativeBridge.BLE_INGRESS_CLOSED) {
                inboundByAddr[device.address]?.let(::closeLink)
            }
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray,
        ) {
            if (!running || !radioActive) {
                return
            }
            val subscribing = value.isNotEmpty() && value[0].toInt() != 0
            var responseStatus = BluetoothGatt.GATT_SUCCESS
            if (descriptor.characteristic.uuid == COLUMBA_TX) {
                if (subscribing) {
                    if (columbaSubscribedCentrals.containsKey(device.address) ||
                        columbaSubscribedCentrals.size < peerCapacity
                    ) {
                        columbaSubscribedCentrals[device.address] = device
                        Log.i(TAG, "columba central ${device.address} subscribed; awaiting identity")
                    } else {
                        responseStatus = ATT_INSUFFICIENT_RESOURCES
                        Log.w(TAG, "columba subscription capacity rejected ${device.address}")
                    }
                } else {
                    columbaSubscribedCentrals.remove(device.address)
                }
            } else if (
                subscribing &&
                descriptor.characteristic.uuid == NATIVE_CONTROL &&
                inboundByAddr[device.address] == null
            ) {
                if (links.size >= peerCapacity) {
                    responseStatus = ATT_INSUFFICIENT_RESOURCES
                } else {
                    val connId = nextConnId.getAndIncrement()
                    val link = LinkState(connId, device.address, dialed = false, peerProtocol = BlePeerProtocol.Native)
                    link.central = device
                    links[connId] = link
                    inboundByAddr[device.address] = connId
                    Log.i(TAG, "listener[$connId] ${device.address} subscribed")
                    val octets = parseMac(device.address)
                    if (octets == null) {
                        responseStatus = BluetoothGatt.GATT_FAILURE
                        closeLink(connId)
                    } else {
                        val direct = ByteBuffer.allocateDirect(6)
                        direct.put(octets)
                        if (!NativeBridge.nativeBleLinkUp(connId, direct, RSSI_NONE, false)) {
                            Log.w(TAG, "listener[$connId] lifecycle admission rejected")
                            responseStatus = ATT_INSUFFICIENT_RESOURCES
                            closeLink(connId)
                        } else {
                            reportAttMtu(connId, device.address)
                        }
                    }
                }
            }
            if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, responseStatus, offset, null)
            }
        }

        override fun onNotificationSent(device: BluetoothDevice, status: Int) {
            if (!running || !radioActive) {
                return
            }
            val connId = inboundByAddr[device.address] ?: return
            val link = links[connId] ?: return
            if (link.completeGattOperation(GattOperationKind.ServerNotify)) {
                NativeBridge.nativeBleWakePumps()
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    Log.w(TAG, "notification failed[$connId] status=$status")
                    closeLink(connId)
                }
            }
        }
    }

    private fun handleColumbaRxWrite(device: BluetoothDevice, value: ByteArray): Int {
        val address = device.address
        val existingConnId = inboundByAddr[address]
        if (existingConnId == null) {
            if (value.size != COLUMBA_IDENTITY_LEN) {
                Log.w(TAG, "columba RX from $address before identity (${value.size}B), dropping")
                return NativeBridge.BLE_INGRESS_CLOSED
            }
            val octets = parseMac(address) ?: return NativeBridge.BLE_INGRESS_CLOSED
            val connId = nextConnId.getAndIncrement()
            val link = LinkState(connId, address, dialed = false, peerProtocol = BlePeerProtocol.Columba)
            link.central = columbaSubscribedCentrals[address] ?: device
            link.peerIdentity = value.copyOf()
            links[connId] = link
            inboundByAddr[address] = connId
            Log.i(TAG, "columba listener[$connId] $address identity ${value.size}B")
            val admitted = NativeBridge.nativeBleColumbaLinkUp(
                connId,
                directBufferOf(octets),
                RSSI_NONE,
                false,
                directBufferOf(value),
            )
            if (!admitted) {
                Log.w(TAG, "columba listener[$connId] lifecycle admission rejected")
                closeLink(connId)
                return NativeBridge.BLE_INGRESS_CLOSED
            }
            return NativeBridge.BLE_INGRESS_ACCEPTED
        }

        val link = links[existingConnId]
        if (link?.peerProtocol == BlePeerProtocol.Columba &&
            value.size == COLUMBA_IDENTITY_LEN &&
            link.peerIdentity?.contentEquals(value) == true
        ) {
            Log.i(TAG, "columba listener[$existingConnId] duplicate identity consumed")
            return NativeBridge.BLE_INGRESS_ACCEPTED
        }

        return deliverGattInbound(existingConnId, true, value)
    }

    private fun reportAttMtu(connId: Int, address: String) {
        attMtuByAddr[address]?.let { NativeBridge.nativeBleSetMtu(connId, it) }
    }

    private fun deliverGattInbound(connId: Int, dataLane: Boolean, value: ByteArray): Int {
        val direct = ByteBuffer.allocateDirect(value.size)
        direct.put(value)
        val admission =
            if (dataLane) {
                NativeBridge.nativeBleDataIn(connId, direct, value.size)
            } else {
                NativeBridge.nativeBleControlIn(connId, direct, value.size)
            }
        if (admission != NativeBridge.BLE_INGRESS_ACCEPTED) {
            val reason = if (admission == NativeBridge.BLE_INGRESS_FULL) "full" else "closed"
            Log.w(TAG, "inbound Bluetooth LE queue $reason[$connId] ${value.size} B")
        }
        return admission
    }

    private fun localBleIdentity(): ByteArray? {
        val direct = ByteBuffer.allocateDirect(COLUMBA_IDENTITY_LEN)
        val n = NativeBridge.nativeBleIdentity(direct)
        if (n != COLUMBA_IDENTITY_LEN) {
            return null
        }
        val out = ByteArray(COLUMBA_IDENTITY_LEN)
        direct.position(0)
        direct.get(out)
        return out
    }

    private fun directBufferOf(bytes: ByteArray): ByteBuffer {
        val direct = ByteBuffer.allocateDirect(bytes.size)
        direct.put(bytes)
        return direct
    }

    private fun rememberDevice(device: BluetoothDevice): Boolean {
        val address = device.address
        if (devices.containsKey(address) || devices.size < deviceCacheCapacity) {
            devices[address] = device
            return true
        }
        val victim = devices.keys.firstOrNull {
            !inboundByAddr.containsKey(it) &&
                !clientByAddr.containsKey(it)
        } ?: return false
        devices.remove(victim)
        devices[address] = device
        return true
    }

    fun start() {
        val adapter = adapter
        if (adapter == null) {
            Log.w(TAG, "bluetooth adapter unavailable")
        } else if (!adapter.isEnabled) {
            Log.w(TAG, "bluetooth adapter unavailable or off")
        }
        running = true
        startRadioStatePump()
        startControlOutPump()
        startDataOutPump()
        startDialPump()
        startPriorityWatch()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) startL2capOpenPump()
    }

    /**
     * Data is moving on [link]: a burst of [PRIORITY_HIGH_BYTES] or more (a file window, not a request or an announce) asks the
     * link's central for a short connection interval, unless a Bluetooth audio device is connected ([bluetoothAudioConnected]). Only the central role can ask; a peripheral keeps what its central chose.
     * [startPriorityWatch] hands it back to BALANCED once the link has been quiet for [PRIORITY_IDLE_MS].
     */
    private fun noteDataTraffic(link: LinkState, bytes: Int) {
        val now = nowMillis()
        if (now - link.lastDataAtMillis > PRIORITY_BURST_GAP_MS) link.burstBytes = 0
        link.lastDataAtMillis = now
        link.burstBytes += bytes
        if (!link.dialed || link.priorityHigh || link.burstBytes < PRIORITY_HIGH_BYTES) return
        val gatt = link.clientGatt ?: return
        // A short connection interval takes airtime from headphones and other Bluetooth audio: stay on BALANCED while one is connected.
        if (bluetoothAudioConnected()) return
        link.priorityHigh = true
        runCatching { gatt.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) }
    }

    /**
     * Whether a Bluetooth audio device (A2DP or headset profile, and LE Audio on Android 13+) is connected. Needs
     * BLUETOOTH_CONNECT on Android 12+, which the app holds (it is declared and needed for GATT); if the check cannot be made
     * (no permission, no adapter) it answers true, so the priority stays BALANCED.
     */
    private fun bluetoothAudioConnected(): Boolean {
        val now = nowMillis()
        // This is called on every data notification (the GATT callback path): the platform answer is a Binder call, so it is
        // asked at most every AUDIO_CACHE_MS, and the Rust side is told whenever the answer changes.
        if (audioCheckedAtMillis != 0L && now - audioCheckedAtMillis < AUDIO_CACHE_MS) return audioConnectedCached
        val connected = queryBluetoothAudioConnected()
        audioCheckedAtMillis = now
        if (connected != audioConnectedCached || !audioReported) {
            audioConnectedCached = connected
            audioReported = true
            runCatching { NativeBridge.nativeBleSetBluetoothAudio(connected) }
        }
        return connected
    }

    @Volatile private var audioConnectedCached = false
    @Volatile private var audioCheckedAtMillis = 0L
    @Volatile private var audioReported = false

    @SuppressLint("MissingPermission")
    private fun queryBluetoothAudioConnected(): Boolean {
        val adapter = adapter ?: return true
        val profiles = ArrayList<Int>()
        profiles.add(BluetoothProfile.A2DP)
        profiles.add(BluetoothProfile.HEADSET)
        if (Build.VERSION.SDK_INT >= 33) profiles.add(BluetoothProfile.LE_AUDIO)
        return try {
            profiles.any { adapter.getProfileConnectionState(it) == BluetoothProfile.STATE_CONNECTED }
        } catch (_: SecurityException) {
            true
        }
    }

    private fun startPriorityWatch() {
        startWorker("priority-watch") {
            while (running) {
                Thread.sleep(PRIORITY_WATCH_MS)
                val now = nowMillis()
                // Refreshes the cached audio state (and Rust's copy of it) while the radio runs, so a peripheral-only phone
                // learns of headphones too; with audio connected no link stays at HIGH, whichever role started it.
                val audio = bluetoothAudioConnected()
                for (link in links.values) {
                    if (link.priorityHigh && (audio || now - link.lastDataAtMillis >= PRIORITY_IDLE_MS)) {
                        link.priorityHigh = false
                        link.burstBytes = 0
                        val gatt = link.clientGatt ?: continue
                        runCatching { gatt.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_BALANCED) }
                    }
                }
            }
        }
    }

    fun isRadioActive(): Boolean = running && radioActive &&
        (!scanningWanted || scanStarts.isStarted()) &&
        (!advertisingWanted || advertisingStarts.isStarted())

    private fun startWorker(name: String, task: () -> Unit) {
        startOwnedWorker(name, false, null, task)
    }

    private fun startRadioWorker(name: String, task: () -> Unit) {
        startOwnedWorker(name, true, null, task)
    }

    private fun startLinkWorker(connId: Int, name: String, task: () -> Unit) {
        startOwnedWorker(name, true, connId, task)
    }

    private fun startOwnedWorker(
        name: String,
        radioScoped: Boolean,
        connId: Int?,
        task: () -> Unit,
    ) {
        val worker = Thread {
            try {
                task()
            } catch (_: InterruptedException) {
            } finally {
                val current = Thread.currentThread()
                workers.remove(current)
                radioWorkers.remove(current)
                if (connId != null) {
                    linkWorkers[connId]?.let { owned ->
                        owned.remove(current)
                        if (owned.isEmpty()) {
                            linkWorkers.remove(connId, owned)
                        }
                    }
                }
            }
        }
        worker.name = "CacheBle-$name"
        workers.add(worker)
        if (radioScoped) {
            radioWorkers.add(worker)
        }
        if (connId != null) {
            linkWorkers.computeIfAbsent(connId) { CopyOnWriteArraySet() }.add(worker)
        }
        worker.start()
    }

    private fun startRadioStatePump() {
        startWorker("radio-state") {
            runRadioStatePump(
                NativeBridge, { running }, { radioActive }, ::applyDesiredRadioState, ::maintainRadio,
            )
        }
    }

    private fun maintainRadio() {
        if (!running || !radioActive) return
        // This existing worker wakes at least once per second, including with no native callback.
        // Bound the initial request separately, preserving the existing post-connect GATT budget.
        val now = nowMillis()
        for (link in links.values) {
            if (link.dialed && (link.expireInitialConnection(now, CLIENT_CONNECT_TIMEOUT_MS) ||
                    link.gattState.expireStartup(now, CLIENT_LINK_READY_TIMEOUT_MS))) {
                Log.w(TAG, "dialer[${link.connId}] ${link.address} startup deadline; retiring GATT")
                closeLink(link.connId)
            }
        }
        val adapter = adapter ?: return
        if (scanningWanted) startScan(adapter)
        if (advertisingWanted && gattServer != null) {
            refreshAdvertisement() // cache: group-only-links
            startAdvertise(adapter)
        }
    }

    @Synchronized
    private fun applyDesiredRadioState(state: Int) {
        val wantRadio = (state and NativeBridge.BLE_RADIO_ENABLED) != 0
        advertisingWanted = (state and NativeBridge.BLE_RADIO_ADVERTISING) != 0
        scanningWanted = (state and NativeBridge.BLE_RADIO_SCANNING) != 0
        if (!running || !wantRadio) {
            stopRadio()
            return
        }
        val adapter = adapter
        if (adapter == null || !adapter.isEnabled) {
            if (radioActive) {
                Log.w(TAG, "bluetooth adapter unavailable or off")
            }
            stopRadio()
            return
        }
        radioActive = true
        if (!startL2capListener(adapter)) {
            radioActive = false
            return
        }
        if (scanningWanted) {
            startScan(adapter)
        } else {
            stopScan()
        }
        if (advertisingWanted) {
            startGattServer()
            if (gattServer != null) {
                startAdvertise(adapter)
            }
        } else {
            stopAdvertise()
        }
    }

    private fun startL2capListener(adapter: BluetoothAdapter): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            NativeBridge.nativeBleSetPsm(0)
            return true
        }
        if (!running || !radioActive || l2capServer != null) {
            return l2capServer != null
        }
        val server = try {
            adapter.listenUsingInsecureL2capChannel()
        } catch (e: Exception) {
            Log.w(TAG, "l2cap listen failed: $e")
            // GATT remains usable when a device cannot publish an LE credit-based channel.
            NativeBridge.nativeBleSetPsm(0)
            return true
        }
        l2capServer = server
        val psm = server.psm
        Log.i(TAG, "l2cap listener published psm=$psm")
        NativeBridge.nativeBleSetPsm(psm)
        startRadioWorker("l2cap-listener") {
            while (running && radioActive) {
                val socket = try {
                    server.accept()
                } catch (e: Exception) {
                    Log.w(TAG, "l2cap accept ended: $e")
                    break
                }
                if (!radioActive) {
                    runCatching { socket.close() }
                    break
                }
                val address = socket.remoteDevice?.address
                val connId = address?.let { inboundByAddr[it] }
                if (connId == null) {
                    Log.w(TAG, "l2cap accept from $address with no listener link, dropping")
                    runCatching { socket.close() }
                    continue
                }
                Log.i(TAG, "l2cap accepted[$connId] from $address")
                links[connId]?.l2capSocket = socket
                NativeBridge.nativeBleL2capUp(connId)
                startL2capPumps(connId, socket)
            }
        }
        return true
    }

    private fun startL2capPumps(connId: Int, socket: BluetoothSocket) {
        startLinkWorker(connId, "l2cap-in-$connId") {
            val input = socket.inputStream
            val buf = ByteArray(L2CAP_CHUNK)
            val direct = ByteBuffer.allocateDirect(L2CAP_CHUNK)
            while (running && radioActive && links.containsKey(connId)) {
                val n = try {
                    input.read(buf)
                } catch (e: Exception) {
                    break
                }
                if (n < 0) break
                if (n > 0) {
                    direct.clear()
                    direct.put(buf, 0, n)
                    if (!NativeBridge.nativeBleL2capIn(connId, direct, n)) {
                        Log.w(TAG, "inbound L2CAP queue full or closed[$connId] ${n}B")
                        break
                    }
                }
            }
            closeLink(connId)
        }
        startLinkWorker(connId, "l2cap-out-$connId") {
            val output = socket.outputStream
            val direct = ByteBuffer.allocateDirect(L2CAP_CHUNK)
            val scratch = ByteArray(L2CAP_CHUNK)
            var generation = NativeBridge.nativeBleWorkGeneration()
            while (running && radioActive && links.containsKey(connId)) {
                direct.clear()
                val n = NativeBridge.nativeBleL2capOut(connId, direct)
                if (n > 0) {
                    direct.position(0)
                    direct.get(scratch, 0, n)
                    try {
                        output.write(scratch, 0, n)
                        output.flush()
                    } catch (e: Exception) {
                        break
                    }
                } else {
                    generation = NativeBridge.nativeBleWaitForWork(generation, 0)
                }
            }
        }
    }

    private fun startControlOutPump() {
        startWorker("control-out") {
            val direct = ByteBuffer.allocateDirect(CONTROL_CHUNK)
            val scratch = ByteArray(CONTROL_CHUNK)
            var generation = NativeBridge.nativeBleWorkGeneration()
            while (running) {
                if (!radioActive) {
                    generation = NativeBridge.nativeBleWaitForWork(generation, 0)
                    continue
                }
                var pending = false
                var progressed = false
                for (link in links.values) {
                    direct.clear()
                    val n = NativeBridge.nativeBleControlOut(link.connId, direct)
                    if (n > 0) {
                        pending = true
                        direct.position(0)
                        direct.get(scratch, 0, n)
                        when (deliverControl(link, scratch.copyOf(n))) {
                            OutboundAdmission.Accepted -> {
                                progressed = NativeBridge.nativeBleCommitControlOut(link.connId)
                                if (!progressed) {
                                    Log.w(TAG, "control ownership commit failed[${link.connId}]")
                                    closeLink(link.connId)
                                }
                            }
                            OutboundAdmission.Busy -> {}
                            OutboundAdmission.Terminal -> closeLink(link.connId)
                        }
                    }
                }
                if (!progressed) {
                    generation = NativeBridge.nativeBleWaitForWork(
                        generation,
                        if (pending) GATT_BUSY_RETRY_MS else 0,
                    )
                }
            }
        }
    }

    private fun deliverControl(link: LinkState, payload: ByteArray): OutboundAdmission {
        if (link.peerProtocol == BlePeerProtocol.Columba) {
            Log.w(TAG, "control queued for Columba link[${link.connId}]")
            return OutboundAdmission.Terminal
        }
        if (link.dialed) {
            val char = link.clientControl ?: return OutboundAdmission.Terminal
            return clientWriteAdmission(
                link,
                char,
                payload,
                BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT,
                "control",
            )
        }
        val char = controlChar ?: return OutboundAdmission.Terminal
        return serverNotifyAdmission(link, char, payload, "control")
    }

    private fun clientWriteAdmission(
        link: LinkState,
        char: BluetoothGattCharacteristic,
        payload: ByteArray,
        type: Int,
        lane: String,
    ): OutboundAdmission {
        val gatt = link.clientGatt ?: return OutboundAdmission.Terminal
        val responseBearing = type == BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
        val operation = PendingGattOperation(GattOperationKind.ClientWrite, char.uuid)
        if (responseBearing && !link.beginGattOperation(operation)) {
            return OutboundAdmission.Busy
        }
        val result = try {
            writeGattCharacteristic(gatt, char, payload, type)
        } catch (e: Exception) {
            if (responseBearing) {
                link.cancelGattOperation(operation)
            }
            Log.w(TAG, "$lane write[${link.connId}]: $e")
            return OutboundAdmission.Terminal
        }
        if (result == BluetoothGatt.GATT_SUCCESS) {
            return OutboundAdmission.Accepted
        }
        if (responseBearing) {
            link.cancelGattOperation(operation)
        }
        if (result == ERROR_GATT_WRITE_REQUEST_BUSY) {
            return OutboundAdmission.Busy
        }
        Log.w(TAG, "$lane write rejected[${link.connId}] result=$result")
        return OutboundAdmission.Terminal
    }

    private fun serverNotifyAdmission(
        link: LinkState,
        char: BluetoothGattCharacteristic,
        payload: ByteArray,
        lane: String,
    ): OutboundAdmission {
        val central = link.central ?: return OutboundAdmission.Terminal
        val server = gattServer ?: return OutboundAdmission.Terminal
        val operation = PendingGattOperation(GattOperationKind.ServerNotify, char.uuid)
        if (!link.beginGattOperation(operation)) {
            return OutboundAdmission.Busy
        }
        val result = try {
            notifyGattCharacteristic(server, central, char, payload)
        } catch (e: Exception) {
            link.cancelGattOperation(operation)
            Log.w(TAG, "$lane notify[${link.connId}]: $e")
            return OutboundAdmission.Terminal
        }
        if (result == BluetoothGatt.GATT_SUCCESS) {
            return OutboundAdmission.Accepted
        }
        link.cancelGattOperation(operation)
        if (result == ERROR_GATT_WRITE_REQUEST_BUSY) {
            return OutboundAdmission.Busy
        }
        Log.w(TAG, "$lane notify rejected[${link.connId}] result=$result")
        return OutboundAdmission.Terminal
    }

    private fun startDataOutPump() {
        startWorker("data-out") {
            val direct = ByteBuffer.allocateDirect(DATA_CHUNK)
            val scratch = ByteArray(DATA_CHUNK)
            var generation = NativeBridge.nativeBleWorkGeneration()
            while (running) {
                if (!radioActive) {
                    generation = NativeBridge.nativeBleWaitForWork(generation, 0)
                    continue
                }
                var pending = false
                var progressed = false
                for (link in links.values) {
                    direct.clear()
                    val n = NativeBridge.nativeBleDataOut(link.connId, direct)
                    if (n > 0) {
                        pending = true
                        Log.i(TAG, "data out[${link.connId}] ${n}B")
                        direct.position(0)
                        direct.get(scratch, 0, n)
                        when (deliverData(link, scratch.copyOf(n))) {
                            OutboundAdmission.Accepted -> {
                                noteDataTraffic(link, n)
                                progressed = NativeBridge.nativeBleCommitDataOut(link.connId)
                                if (!progressed) {
                                    Log.w(TAG, "data ownership commit failed[${link.connId}]")
                                    closeLink(link.connId)
                                }
                            }
                            OutboundAdmission.Busy -> {}
                            OutboundAdmission.Terminal -> closeLink(link.connId)
                        }
                    }
                }
                if (!progressed) {
                    generation = NativeBridge.nativeBleWaitForWork(
                        generation,
                        if (pending) GATT_BUSY_RETRY_MS else 0,
                    )
                }
            }
        }
    }

    private fun deliverData(link: LinkState, payload: ByteArray): OutboundAdmission {
        if (link.dialed) {
            val char = link.clientData ?: return OutboundAdmission.Terminal
            val writeType =
                if (link.peerProtocol == BlePeerProtocol.Columba && payload.size == COLUMBA_IDENTITY_LEN) {
                    BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                } else {
                    BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                }
            return clientWriteAdmission(link, char, payload, writeType, "data")
        }
        val char = if (link.peerProtocol == BlePeerProtocol.Columba) columbaTxChar else dataChar
        char ?: return OutboundAdmission.Terminal
        return serverNotifyAdmission(link, char, payload, "data")
    }

    private fun startDialPump() {
        startWorker("dial") {
            val direct = ByteBuffer.allocateDirect(6)
            val octets = ByteArray(6)
            var generation = NativeBridge.nativeBleWorkGeneration()
            while (running) {
                if (!radioActive) {
                    generation = NativeBridge.nativeBleWaitForWork(generation, 0)
                    continue
                }
                // Policy Reject queues closes before redials; drain them first so inbound
                // occupancy does not block the opener from dialing as central.
                var closed = false
                while (true) {
                    val connId = NativeBridge.nativeBleNextClose()
                    if (connId < 0) {
                        break
                    }
                    Log.i(TAG, "policy close[$connId]")
                    closeLink(connId)
                    closed = true
                }
                if (closed) {
                    continue
                }
                direct.clear()
                if (!NativeBridge.nativeBleNextDial(direct)) {
                    generation = NativeBridge.nativeBleWaitForWork(generation, 0)
                    continue
                }
                direct.position(0)
                direct.get(octets, 0, 6)
                val address = formatMac(octets)
                val device = devices[address]
                if (device == null) {
                    Log.w(TAG, "dial $address requested but device not sighted")
                    continue
                }
                startClientDial(device)
            }
        }
    }

    private fun startClientDial(device: BluetoothDevice) {
        val link = synchronized(this) {
            val address = device.address
            if (!running || !radioActive || inboundByAddr.containsKey(address) ||
                clientByAddr.containsKey(address)
            ) return
            val connId = nextConnId.getAndIncrement()
            LinkState(connId, address, dialed = true, peerProtocol = BlePeerProtocol.Native).also {
                it.beginClientRequest(nowMillis())
                links[connId] = it
                clientByAddr[address] = connId
            }
        }
        val callback = clientCallback(link.connId, link.address, link)
        Log.i(TAG, "dialing[${link.connId}] ${link.address} as gatt client")
        val gatt = try {
            openGatt(device, callback)
        } catch (error: Exception) {
            Log.w(TAG, "dialer[${link.connId}] connection request failed: $error")
            closeLink(link.connId)
            return
        }
        if (gatt == null) {
            Log.w(TAG, "dialer[${link.connId}] connection request returned no GATT")
            closeLink(link.connId)
        } else if (!link.claimClientGatt(gatt)) {
            // A synchronous callback may already have failed, or the deadline may have retired
            // this attempt while connectGatt was returning. Never assign this handle to a new one.
            runCatching { gatt.disconnect() }
            runCatching { gatt.close() }
        }
    }

    @TargetApi(Build.VERSION_CODES.Q)
    private fun startL2capOpenPump() {
        startWorker("l2cap-open") {
            val direct = ByteBuffer.allocateDirect(6)
            val raw = ByteArray(6)
            var generation = NativeBridge.nativeBleWorkGeneration()
            while (running) {
                if (!radioActive) {
                    generation = NativeBridge.nativeBleWaitForWork(generation, 0)
                    continue
                }
                direct.clear()
                if (!NativeBridge.nativeBleNextL2capOpen(direct)) {
                    generation = NativeBridge.nativeBleWaitForWork(generation, 0)
                    continue
                }
                direct.position(0)
                direct.get(raw, 0, 6)
                val connId = ((raw[0].toInt() and 0xff) shl 24) or
                    ((raw[1].toInt() and 0xff) shl 16) or
                    ((raw[2].toInt() and 0xff) shl 8) or
                    (raw[3].toInt() and 0xff)
                val psm = ((raw[4].toInt() and 0xff) shl 8) or (raw[5].toInt() and 0xff)
                val link = links[connId]
                val device = link?.let { it.central ?: it.clientGatt?.device ?: devices[it.address] }
                if (device == null) {
                    Log.w(TAG, "l2cap open[$connId] psm=$psm but no device")
                    continue
                }
                if (!l2capOpening.add(connId)) {
                    continue
                }
                startLinkWorker(connId, "l2cap-open-$connId") {
                    var attempt = 0
                    var opened = false
                    try {
                        while (attempt < L2CAP_OPEN_RETRIES &&
                            !opened &&
                            running &&
                            radioActive &&
                            links.containsKey(connId)
                        ) {
                            val socket = try {
                                device.createInsecureL2capChannel(psm)
                            } catch (e: Exception) {
                                attempt++
                                Log.w(TAG, "l2cap client[$connId] psm=$psm attempt=$attempt failed: $e")
                                if (attempt < L2CAP_OPEN_RETRIES) {
                                    Thread.sleep(L2CAP_OPEN_RETRY_MS)
                                }
                                continue
                            }
                            link.openingL2capSocket = socket
                            try {
                                socket.connect()
                                if (!running || !radioActive || !links.containsKey(connId)) {
                                    runCatching { socket.close() }
                                    break
                                }
                                Log.i(TAG, "l2cap client[$connId] connected to psm=$psm attempt=$attempt")
                                link.openingL2capSocket = null
                                link.l2capSocket = socket
                                NativeBridge.nativeBleL2capUp(connId)
                                startL2capPumps(connId, socket)
                                opened = true
                            } catch (e: Exception) {
                                attempt++
                                runCatching { socket.close() }
                                Log.w(TAG, "l2cap client[$connId] psm=$psm attempt=$attempt failed: $e")
                                if (attempt < L2CAP_OPEN_RETRIES) {
                                    Thread.sleep(L2CAP_OPEN_RETRY_MS)
                                }
                            } finally {
                                if (link.openingL2capSocket === socket) {
                                    link.openingL2capSocket = null
                                }
                            }
                        }
                    } finally {
                        l2capOpening.remove(connId)
                    }
                    if (!opened && running && radioActive && links.containsKey(connId)) {
                        Log.w(TAG, "l2cap client[$connId] psm=$psm gave up after $attempt attempts; staying on GATT")
                    }
                }
            }
        }
    }

    private fun clientCallback(connId: Int, address: String, owned: LinkState): BluetoothGattCallback =
        object : BleNotificationCallback() {
            private fun current(gatt: BluetoothGatt): LinkState? =
                links[connId]?.takeIf { it === owned && it.clientGatt === gatt }

            override fun onServiceChanged(gatt: BluetoothGatt) {
                current(gatt) ?: return
                // Discovered characteristics and subscriptions belong to this database incarnation.
                // Retire it through the normal close path; a new connection discovers afresh.
                Log.w(TAG, "dialer[$connId] service database changed; retiring connection")
                closeLink(connId)
            }

            override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
                if (!running || !radioActive || links[connId] !== owned) {
                    runCatching { gatt.disconnect() }
                    runCatching { gatt.close() }
                    if (links[connId] === owned) closeLink(connId)
                    return
                }
                if (!owned.claimClientGatt(gatt)) {
                    runCatching { gatt.disconnect() }
                    runCatching { gatt.close() }
                    return
                }
                if (newState == BluetoothProfile.STATE_CONNECTED) {
                    val link = current(gatt) ?: return
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        closeLink(connId)
                        return
                    }
                    when (link.connectClientOnce(gatt, nowMillis())) {
                        ClientConnectionAdmission.Duplicate -> return
                        ClientConnectionAdmission.Expired, ClientConnectionAdmission.Retired -> {
                            closeLink(connId)
                            return
                        }
                        ClientConnectionAdmission.Connected -> {}
                    }
                    val mtuOperation = PendingGattOperation(GattOperationKind.Mtu, null)
                    if (!link.beginGattOperation(mtuOperation)) {
                        closeLink(connId)
                        return
                    }
                    val mtuRequested = runCatching { gatt.requestMtu(MAX_ATT_MTU) }.getOrDefault(false)
                    Log.i(TAG, "dialer[$connId] connected; requested mtu=$mtuRequested")
                    if (!mtuRequested) {
                        link.cancelGattOperation(mtuOperation)
                        requestClientServices(gatt, link, "mtu request rejected")
                    }
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                    Log.i(TAG, "dialer[$connId] $address disconnected status=$status")
                    closeLink(connId)
                }
            }

            override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
                if (!running || !radioActive) {
                    return
                }
                val link = current(gatt) ?: return
                if (!link.completeGattOperation(GattOperationKind.Mtu)) {
                    return
                }
                Log.i(TAG, "dialer[$connId] att mtu=$mtu status=$status")
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    attMtuByAddr[address] = mtu
                    reportAttMtu(connId, address)
                }
                requestClientServices(gatt, link, "mtu changed")
            }

            override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
                if (!running || !radioActive) {
                    return
                }
                val link = current(gatt) ?: return
                if (!link.completeGattOperation(GattOperationKind.ServiceDiscovery)) {
                    return
                }
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    Log.w(TAG, "dialer[$connId] service discovery failed status=$status")
                    closeLink(connId)
                    return
                }
                val service = gatt.getService(PRNS_SERVICE)
                if (service == null) {
                    Log.w(TAG, "dialer[$connId] no Prns service")
                    closeLink(connId)
                    return
                }
                val nativeControl = service.getCharacteristic(NATIVE_CONTROL)
                if (nativeControl != null) {
                    val nativeData = service.getCharacteristic(NATIVE_DATA)
                    val controlCccd = nativeControl.getDescriptor(CCCD)
                    val dataCccd = nativeData?.getDescriptor(CCCD)
                    if (nativeData == null || controlCccd == null || dataCccd == null) {
                        Log.w(TAG, "dialer[$connId] incomplete native notification profile")
                        closeLink(connId)
                        return
                    }
                    link.clientControl = nativeControl
                    link.clientData = nativeData
                    val registered = runCatching {
                        gatt.setCharacteristicNotification(nativeData, true) &&
                            gatt.setCharacteristicNotification(nativeControl, true)
                    }.getOrDefault(false)
                    if (!registered || !link.gattState.expectNativeSubscriptions(
                            nativeControl.uuid,
                            nativeData.uuid,
                        )
                    ) {
                        Log.w(TAG, "dialer[$connId] native notification registration failed")
                        closeLink(connId)
                        return
                    }
                    if (!startDescriptorWrite(connId, gatt, controlCccd)) {
                        closeLink(connId)
                    }
                    return
                }

                val columbaRx = service.getCharacteristic(COLUMBA_RX)
                val columbaTx = service.getCharacteristic(COLUMBA_TX)
                val columbaIdentity = service.getCharacteristic(COLUMBA_IDENTITY)
                if (columbaRx == null || columbaTx == null || columbaIdentity == null) {
                    Log.w(TAG, "dialer[$connId] no native or Columba characteristic set")
                    closeLink(connId)
                    return
                }
                link.apply {
                    peerProtocol = BlePeerProtocol.Columba
                    clientData = columbaRx
                    clientColumbaTx = columbaTx
                }
                Log.i(TAG, "dialer[$connId] found Columba profile; reading identity")
                if (!startCharacteristicRead(connId, gatt, columbaIdentity)) {
                    Log.w(TAG, "dialer[$connId] Columba identity read did not start")
                    runCatching { gatt.disconnect() }
                }
            }

            override fun onCharacteristicRead(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
                status: Int,
            ) {
                handleClientCharacteristicRead(connId, address, gatt, characteristic, value, status)
            }

            @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
            override fun onCharacteristicRead(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                status: Int,
            ) {
                handleClientCharacteristicRead(
                    connId,
                    address,
                    gatt,
                    characteristic,
                    characteristic.value ?: ByteArray(0),
                    status,
                )
            }

            private fun handleClientCharacteristicRead(
                connId: Int,
                address: String,
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
                status: Int,
            ) {
                if (!running || !radioActive) {
                    return
                }
                if (characteristic.uuid != COLUMBA_IDENTITY) {
                    return
                }
                val link = current(gatt) ?: return
                if (!link.completeGattOperation(
                        GattOperationKind.CharacteristicRead,
                        characteristic.uuid,
                    )
                ) {
                    return
                }
                if (status != BluetoothGatt.GATT_SUCCESS || value.size != COLUMBA_IDENTITY_LEN) {
                    Log.w(
                        TAG,
                        "dialer[$connId] Columba identity read failed status=$status size=${value.size}",
                    )
                    runCatching { gatt.disconnect() }
                    return
                }
                val tx = link.clientColumbaTx
                if (tx == null) {
                    Log.w(TAG, "dialer[$connId] Columba TX missing after identity read")
                    runCatching { gatt.disconnect() }
                    return
                }
                link.peerIdentity = value.copyOf()
                gatt.setCharacteristicNotification(tx, true)
                val cccd = tx.getDescriptor(CCCD)
                if (cccd != null) {
                    if (!startDescriptorWrite(connId, gatt, cccd)) {
                        runCatching { gatt.disconnect() }
                    }
                } else {
                    Log.w(TAG, "dialer[$connId] Columba TX CCCD null")
                    runCatching { gatt.disconnect() }
                }
            }

            override fun onDescriptorWrite(
                gatt: BluetoothGatt,
                descriptor: BluetoothGattDescriptor,
                status: Int,
            ) {
                if (!running || !radioActive) {
                    return
                }
                val link = current(gatt) ?: return
                if (descriptor.uuid != CCCD) {
                    return
                }
                if (!link.completeGattOperation(
                        GattOperationKind.DescriptorWrite,
                        descriptor.characteristic.uuid,
                    )
                ) {
                    return
                }
                Log.i(
                    TAG,
                    "dialer[$connId] cccd ${descriptor.characteristic.uuid} status=$status",
                )
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    Log.w(TAG, "dialer[$connId] subscription failed status=$status")
                    closeLink(connId)
                    return
                }
                if (descriptor.characteristic.uuid == COLUMBA_TX) {
                    val identity = link.peerIdentity
                    if (identity == null) {
                        Log.w(TAG, "dialer[$connId] Columba TX subscribe failed status=$status")
                        runCatching { gatt.disconnect() }
                        return
                    }
                    if (!link.gattState.markReady()) {
                        return
                    }
                    Log.i(TAG, "dialer[$connId] $address subscribed (Columba TX ready)")
                    linkedConnIds.add(connId)
                    val octets = parseMac(address)
                    if (octets != null) {
                        if (!NativeBridge.nativeBleColumbaLinkUp(
                            connId,
                            directBufferOf(octets),
                            RSSI_NONE,
                            true,
                            directBufferOf(identity),
                        )) {
                            Log.w(TAG, "dialer[$connId] Columba lifecycle admission rejected")
                            closeLink(connId)
                        }
                    }
                    return
                }
                if (link.peerProtocol != BlePeerProtocol.Native ||
                    !link.gattState.completeNativeSubscription(descriptor.characteristic.uuid)
                ) {
                    return
                }
                if (descriptor.characteristic.uuid == NATIVE_CONTROL) {
                    val dataCccd = link.clientData?.getDescriptor(CCCD)
                    if (dataCccd == null || !startDescriptorWrite(connId, gatt, dataCccd)) {
                        closeLink(connId)
                    }
                    return
                }
                if (descriptor.characteristic.uuid != NATIVE_DATA || !link.gattState.markReady()) {
                    return
                }
                Log.i(TAG, "dialer[$connId] $address subscribed (control + data ready)")
                linkedConnIds.add(connId)
                val octets = parseMac(address)
                if (octets != null) {
                    val direct = ByteBuffer.allocateDirect(6)
                    direct.put(octets)
                    if (!NativeBridge.nativeBleLinkUp(connId, direct, RSSI_NONE, true)) {
                        Log.w(TAG, "dialer[$connId] lifecycle admission rejected")
                        closeLink(connId)
                    } else {
                        reportAttMtu(connId, address)
                    }
                }
            }

            override fun onCharacteristicWrite(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                status: Int,
            ) {
                if (!running || !radioActive) {
                    return
                }
                val link = current(gatt) ?: return
                if (link.completeGattOperation(GattOperationKind.ClientWrite, characteristic.uuid)) {
                    NativeBridge.nativeBleWakePumps()
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        Log.w(TAG, "write completion failed[$connId] status=$status")
                        closeLink(connId)
                    }
                }
            }

            override fun onNotification(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
            ) {
                if (!running || !radioActive) {
                    return
                }
                val notified = current(gatt) ?: return
                val dataLane = characteristic.uuid == NATIVE_DATA || characteristic.uuid == COLUMBA_TX
                if (dataLane) noteDataTraffic(notified, value.size)
                Log.i(TAG, "dialer[$connId] notify ${if (dataLane) "DATA" else "CONTROL"} ${value.size}B")
                if (deliverGattInbound(connId, dataLane, value) == NativeBridge.BLE_INGRESS_CLOSED) {
                    closeLink(connId)
                }
            }
        }

    private fun requestClientServices(gatt: BluetoothGatt, link: LinkState, reason: String) {
        if (!link.gattState.beginServiceDiscovery()) {
            return
        }
        val operation = PendingGattOperation(GattOperationKind.ServiceDiscovery, null)
        val started = runCatching { gatt.discoverServices() }.getOrDefault(false)
        Log.i(TAG, "dialer[${link.connId}] discovering services after $reason started=$started")
        if (!started) {
            link.cancelGattOperation(operation)
            runCatching { gatt.disconnect() }
        }
    }

    private fun startCharacteristicRead(
        connId: Int,
        gatt: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic,
    ): Boolean {
        val link = links[connId] ?: return false
        val operation = PendingGattOperation(
            GattOperationKind.CharacteristicRead,
            characteristic.uuid,
        )
        if (!link.beginGattOperation(operation)) {
            return false
        }
        if (runCatching { gatt.readCharacteristic(characteristic) }.getOrDefault(false)) {
            return true
        }
        link.cancelGattOperation(operation)
        return false
    }

    private fun startDescriptorWrite(
        connId: Int,
        gatt: BluetoothGatt,
        descriptor: BluetoothGattDescriptor,
    ): Boolean {
        val link = links[connId] ?: return false
        val operation = PendingGattOperation(
            GattOperationKind.DescriptorWrite,
            descriptor.characteristic.uuid,
        )
        if (!link.beginGattOperation(operation)) {
            return false
        }
        val result = runCatching {
            writeGattDescriptor(gatt, descriptor, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
        }.getOrDefault(BluetoothGatt.GATT_FAILURE)
        if (result == BluetoothGatt.GATT_SUCCESS) {
            return true
        }
        link.cancelGattOperation(operation)
        Log.w(TAG, "dialer[$connId] descriptor write rejected result=$result")
        return false
    }

    @Synchronized
    private fun closeLink(connId: Int) {
        val link = links.remove(connId)
        val current = Thread.currentThread()
        val ownedWorkers = linkWorkers.remove(connId).orEmpty().filter { it !== current }
        if (link == null) {
            ownedWorkers.forEach(Thread::interrupt)
            // A Rust close request owns its slot until this acknowledgement. The physical link may
            // already be gone, but the lifecycle transition still has to complete.
            NativeBridge.nativeBleDisconnected(connId)
            return
        }
        attMtuByAddr.remove(link.address)
        link.gattState.close()
        if (inboundByAddr.remove(link.address, connId)) {
            columbaSubscribedCentrals.remove(link.address)
        }
        clientByAddr.remove(link.address, connId)
        if (link.dialed && !linkedConnIds.remove(connId)) {
            parseMac(link.address)?.let { octets ->
                if (!NativeBridge.nativeBleDialFailed(directBufferOf(octets))) {
                    Log.w(TAG, "dialer[$connId] failure event admission rejected")
                }
            }
        }
        runCatching { link.openingL2capSocket?.close() }
        runCatching { link.l2capSocket?.close() }
        if (!link.dialed) {
            link.central?.let { central -> runCatching { gattServer?.cancelConnection(central) } }
        }
        val clientGatt = link.retireClientGatt()
        runCatching { clientGatt?.disconnect() }
        runCatching { clientGatt?.close() }
        ownedWorkers.forEach(Thread::interrupt)
        NativeBridge.nativeBleDisconnected(connId)
    }

    private fun startGattServer() {
        if (!running || !radioActive || gattServer != null) {
            return
        }
        val manager = bluetoothManager ?: return
        val server = try {
            manager.openGattServer(context, gattServerCallback)
        } catch (e: SecurityException) {
            Log.w(TAG, "openGattServer denied: $e")
            return
        } ?: return
        gattServer = server
        val control = BluetoothGattCharacteristic(
            NATIVE_CONTROL,
            BluetoothGattCharacteristic.PROPERTY_WRITE or
                BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE or
                BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        control.addDescriptor(
            BluetoothGattDescriptor(
                CCCD,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
            ),
        )
        controlChar = control
        val data = BluetoothGattCharacteristic(
            NATIVE_DATA,
            BluetoothGattCharacteristic.PROPERTY_WRITE or
                BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE or
                BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        data.addDescriptor(
            BluetoothGattDescriptor(
                CCCD,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
            ),
        )
        dataChar = data
        val columbaRx = BluetoothGattCharacteristic(
            COLUMBA_RX,
            BluetoothGattCharacteristic.PROPERTY_WRITE or
                BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        columbaRxChar = columbaRx
        val columbaTx = BluetoothGattCharacteristic(
            COLUMBA_TX,
            BluetoothGattCharacteristic.PROPERTY_READ or
                BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_READ,
        )
        columbaTx.addDescriptor(
            BluetoothGattDescriptor(
                CCCD,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
            ),
        )
        columbaTxChar = columbaTx
        val columbaIdentity = BluetoothGattCharacteristic(
            COLUMBA_IDENTITY,
            BluetoothGattCharacteristic.PROPERTY_READ,
            BluetoothGattCharacteristic.PERMISSION_READ,
        )
        columbaIdentityChar = columbaIdentity
        val service = BluetoothGattService(PRNS_SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        service.addCharacteristic(control)
        service.addCharacteristic(data)
        service.addCharacteristic(columbaRx)
        service.addCharacteristic(columbaTx)
        service.addCharacteristic(columbaIdentity)
        runCatching { server.addService(service) }
        Log.i(TAG, "gatt server open; Prns native + Columba service added")
    }

    @Synchronized
    private fun startScan(adapter: BluetoothAdapter) {
        if (!running || !radioActive || !scanningWanted || scanner != null) {
            return
        }
        val scanner = adapter.bluetoothLeScanner ?: return
        val attempt = scanStarts.begin(nowMillis()) ?: return
        val callback = newScanCallback(attempt)
        // cache: group-only-links. No filter on the public Prns UUID any more: a Cache circle UUID (fixed prefix) or the version-4
        // manufacturer data. Rust decides on the code.
        val filters = CircleAdvert.scanFilterSpecs(circleUuidPrefix()).map(::platformFilter)
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_BALANCED)
            .build()
        try {
            this.scanner = scanner
            scanCallback = callback
            scanner.startScan(filters, settings, callback)
            // Android reports start failure asynchronously; there is no scan-start success callback.
            if (scanStarts.started(attempt)) {
                Log.i(TAG, "scanning for circle adverts (${filters.size} filters)")
            }
        } catch (e: SecurityException) {
            Log.w(TAG, "scan permission denied: $e")
            scanFailed(attempt, callback, SCAN_PERMISSION_DENIED)
        } catch (e: IllegalStateException) {
            Log.w(TAG, "scan start unavailable: $e")
            scanFailed(attempt, callback, ScanCallback.SCAN_FAILED_INTERNAL_ERROR)
        } catch (e: IllegalArgumentException) {
            Log.w(TAG, "scan configuration rejected: $e")
            scanFailed(attempt, callback, SCAN_CONFIGURATION_REJECTED)
        }
    }

    private fun platformFilter(spec: ScanFilterSpec): ScanFilter {
        val builder = ScanFilter.Builder()
        val uuid = spec.serviceUuid
        val uuidMask = spec.serviceUuidMask
        if (uuid != null && uuidMask != null) {
            builder.setServiceUuid(ParcelUuid(uuid), ParcelUuid(uuidMask))
        }
        val id = spec.manufacturerId
        val data = spec.manufacturerData
        val mask = spec.manufacturerMask
        if (id != null && data != null && mask != null) {
            builder.setManufacturerData(id, data, mask)
        }
        return builder.build()
    }

    /** The fixed 12-byte Cache circle UUID prefix, from Rust (an empty array if it is not available). */
    private fun circleUuidPrefix(): ByteArray {
        val direct = ByteBuffer.allocateDirect(CircleAdvert.PREFIX_LEN)
        if (NativeBridge.nativeBleCircleUuidPrefix(direct) != CircleAdvert.PREFIX_LEN) return ByteArray(0)
        val out = ByteArray(CircleAdvert.PREFIX_LEN)
        direct.position(0)
        direct.get(out)
        return out
    }

    /** The advert Rust wants broadcast now, as raw bytes, or null when there is nothing to advertise (no circles). */
    private fun circleAdvertBytes(): ByteArray? {
        val direct = ByteBuffer.allocateDirect(CircleAdvert.ADVERT_BUFFER)
        val n = NativeBridge.nativeBleAdvertisement(direct)
        if (n <= 0 || n > CircleAdvert.ADVERT_BUFFER) return null
        val out = ByteArray(n)
        direct.position(0)
        direct.get(out)
        return out
    }

    /**
     * cache: group-only-links. Rust turns the code window and the circle list into new advert bytes; this worker asks about once a
     * second and restarts the advert when they changed. Nothing is advertised while there are no circles.
     */
    @Synchronized
    private fun refreshAdvertisement() {
        if (advertiser == null) return
        val bytes = circleAdvertBytes()
        if (bytes == null || !bytes.contentEquals(advertisedBytes)) {
            Log.i(TAG, "circle advert changed; restarting the advertisement")
            stopAdvertise()
        }
    }

    @Synchronized
    private fun startAdvertise(adapter: BluetoothAdapter) {
        if (!running || !radioActive || !advertisingWanted || advertiser != null) {
            return
        }
        val advertiser = adapter.bluetoothLeAdvertiser ?: return
        // cache: group-only-links. The advert is Rust's: the primary circle UUID as the service UUID, a second code in the
        // manufacturer data, and every code in the scan response. The public Prns UUID is never advertised, and with no circles
        // nothing is.
        val bytes = circleAdvertBytes() ?: return
        val circle = CircleAdvert.parse(bytes, bytes.size) ?: return
        val attempt = advertisingStarts.begin(nowMillis()) ?: return
        val callback = newAdvertiseCallback(attempt)
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_POWER)
            .setConnectable(true)
            .setTimeout(0)
            .build()
        val data = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .addServiceUuid(ParcelUuid(circle.uuid))
            .addManufacturerData(CircleAdvert.COMPANY_ID, circle.mainData)
            .build()
        // cache: group-only-links (step 5). With the Nearby page open and circles set, the scan response carries the Nearby UUID
        // and the version-5 record in place of the code list; with no circles the Nearby advert is the main advert and the scan
        // response is empty.
        val scanResponseBuilder = AdvertiseData.Builder().setIncludeDeviceName(false)
        circle.scanUuid?.let { scanResponseBuilder.addServiceUuid(ParcelUuid(it)) }
        if (circle.scanResponseData.isNotEmpty()) {
            scanResponseBuilder.addManufacturerData(CircleAdvert.COMPANY_ID, circle.scanResponseData)
        }
        val scanResponse = scanResponseBuilder.build()
        try {
            this.advertiser = advertiser
            advertiseCallback = callback
            advertisedBytes = bytes
            advertiser.startAdvertising(settings, data, scanResponse, callback)
        } catch (e: SecurityException) {
            Log.w(TAG, "advertise permission denied: $e")
            advertiseFailed(attempt, callback, ADVERTISE_PERMISSION_DENIED)
        } catch (e: IllegalStateException) {
            Log.w(TAG, "advertise start unavailable: $e")
            advertiseFailed(attempt, callback, AdvertiseCallback.ADVERTISE_FAILED_INTERNAL_ERROR)
        } catch (e: IllegalArgumentException) {
            Log.w(TAG, "advertise configuration rejected: $e")
            advertiseFailed(attempt, callback, ADVERTISE_CONFIGURATION_REJECTED)
        }
    }

    @Synchronized
    private fun scanFailed(attempt: BleStartRetry.Attempt, callback: ScanCallback, errorCode: Int) {
        val retryable = errorCode == ScanCallback.SCAN_FAILED_APPLICATION_REGISTRATION_FAILED ||
            errorCode == ScanCallback.SCAN_FAILED_INTERNAL_ERROR ||
            errorCode == ScanCallback.SCAN_FAILED_OUT_OF_HARDWARE_RESOURCES ||
            errorCode == ScanCallback.SCAN_FAILED_SCANNING_TOO_FREQUENTLY
        val delay = if (errorCode == ScanCallback.SCAN_FAILED_SCANNING_TOO_FREQUENTLY) 60_000L else 0L
        if (!scanStarts.failed(attempt, nowMillis(), retryable, delay)) return
        Log.w(TAG, "scan failed code=$errorCode retryable=$retryable")
        // Stop only this registration. Advertising and established peer connections stay live.
        runCatching { scanner?.stopScan(callback) }
        scanner = null
        scanCallback = null
        NativeBridge.nativeBleWakePumps()
    }

    @Synchronized
    private fun advertiseFailed(attempt: BleStartRetry.Attempt, callback: AdvertiseCallback, errorCode: Int) {
        val retryable = errorCode == AdvertiseCallback.ADVERTISE_FAILED_TOO_MANY_ADVERTISERS ||
            errorCode == AdvertiseCallback.ADVERTISE_FAILED_INTERNAL_ERROR
        if (!advertisingStarts.failed(attempt, nowMillis(), retryable)) return
        Log.w(TAG, "advertise failed code=$errorCode retryable=$retryable")
        runCatching { advertiser?.stopAdvertising(callback) }
        advertiser = null
        advertiseCallback = null
        NativeBridge.nativeBleWakePumps()
    }

    @Synchronized
    private fun stopScan() {
        scanStarts.stop()
        scanCallback?.let { callback -> runCatching { scanner?.stopScan(callback) } }
        scanner = null
        scanCallback = null
    }

    @Synchronized
    private fun stopAdvertise() {
        advertisingStarts.stop()
        advertiseCallback?.let { callback -> runCatching { advertiser?.stopAdvertising(callback) } }
        advertiser = null
        advertiseCallback = null
    }

    fun stop() {
        running = false
        NativeBridge.nativeBleWakePumps()
        stopRadio()
        val current = Thread.currentThread()
        val stopping = workers.filter { it !== current }
        stopping.forEach(Thread::interrupt)
        val deadline = System.nanoTime() + WORKER_SHUTDOWN_TIMEOUT_MS * 1_000_000
        for (worker in stopping) {
            val remainingNanos = deadline - System.nanoTime()
            if (remainingNanos <= 0) {
                break
            }
            worker.join((remainingNanos / 1_000_000).coerceAtLeast(1))
        }
        val remaining = workers.count { it !== current && it.isAlive }
        if (remaining > 0) {
            Log.w(TAG, "$remaining Bluetooth LE workers remained after shutdown deadline")
        }
    }

    @Synchronized
    private fun stopRadio() {
        radioActive = false
        advertisingWanted = false
        scanningWanted = false
        stopScan()
        stopAdvertise()
        runCatching { gattServer?.close() }
        runCatching { l2capServer?.close() }
        for (connId in links.keys.toList()) {
            closeLink(connId)
        }
        scanner = null
        advertiser = null
        gattServer = null
        controlChar = null
        dataChar = null
        columbaRxChar = null
        columbaTxChar = null
        columbaIdentityChar = null
        l2capServer = null
        devices.clear()
        inboundByAddr.clear()
        columbaSubscribedCentrals.clear()
        clientByAddr.clear()
        linkedConnIds.clear()
        l2capOpening.clear()
        val current = Thread.currentThread()
        radioWorkers.filter { it !== current }.forEach(Thread::interrupt)
    }

    private fun parseMac(addr: String): ByteArray? {
        val parts = addr.split(":")
        if (parts.size != 6) {
            return null
        }
        return try {
            ByteArray(6) { parts[it].toInt(16).toByte() }
        } catch (e: NumberFormatException) {
            null
        }
    }

    @SuppressLint("HardwareIds")
    // cache: group-only-links. Only the address tie-break is left here (the lower address dials, so two devices do not dial each
    // other). Whether the result shows a code of one of our circles is decided in Rust, which queues no sighting otherwise, and the
    // version-4 manufacturer data has no role flags to read.
    private fun shouldDial(peerAddress: ByteArray): Boolean {
        val localAddress = runCatching { adapter?.address }.getOrNull()?.let(::parseMac) ?: return true
        if (localAddress.contentEquals(HIDDEN_LOCAL_ADDRESS)) {
            return true
        }
        for (index in localAddress.indices) {
            val local = localAddress[index].toInt() and 0xff
            val peer = peerAddress[index].toInt() and 0xff
            if (local != peer) {
                return local < peer
            }
        }
        return false
    }

    private fun formatMac(octets: ByteArray): String =
        octets.joinToString(":") { "%02X".format(it) }

    @Suppress("DEPRECATION")
    private fun writeGattCharacteristic(
        gatt: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic,
        payload: ByteArray,
        writeType: Int,
    ): Int {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return gatt.writeCharacteristic(characteristic, payload, writeType)
        }
        characteristic.writeType = writeType
        characteristic.value = payload
        return if (gatt.writeCharacteristic(characteristic)) {
            BluetoothGatt.GATT_SUCCESS
        } else {
            BluetoothGatt.GATT_FAILURE
        }
    }

    @Suppress("DEPRECATION")
    private fun notifyGattCharacteristic(
        server: BluetoothGattServer,
        device: BluetoothDevice,
        characteristic: BluetoothGattCharacteristic,
        payload: ByteArray,
    ): Int {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return server.notifyCharacteristicChanged(device, characteristic, false, payload)
        }
        characteristic.value = payload
        return if (server.notifyCharacteristicChanged(device, characteristic, false)) {
            BluetoothGatt.GATT_SUCCESS
        } else {
            BluetoothGatt.GATT_FAILURE
        }
    }

    @Suppress("DEPRECATION")
    private fun writeGattDescriptor(
        gatt: BluetoothGatt,
        descriptor: BluetoothGattDescriptor,
        payload: ByteArray,
    ): Int {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return gatt.writeDescriptor(descriptor, payload)
        }
        descriptor.value = payload
        return if (gatt.writeDescriptor(descriptor)) {
            BluetoothGatt.GATT_SUCCESS
        } else {
            BluetoothGatt.GATT_FAILURE
        }
    }

    private companion object {
        private const val TAG = "CacheBle"
        private const val L2CAP_CHUNK = 2048
        private const val CONTROL_CHUNK = 64
        private const val DATA_CHUNK = 512
        private const val RSSI_NONE = 127
        private const val MAX_ATT_MTU = 517
        private const val CLIENT_CONNECT_TIMEOUT_MS = 8_000L
        private const val CLIENT_LINK_READY_TIMEOUT_MS = 8_000L
        private const val WORKER_SHUTDOWN_TIMEOUT_MS = 2_000L
        private const val GATT_BUSY_RETRY_MS = 4L
        private const val PRIORITY_HIGH_BYTES = 8 * 1024
        private const val PRIORITY_BURST_GAP_MS = 1_000L
        private const val PRIORITY_IDLE_MS = 3_000L
        private const val PRIORITY_WATCH_MS = 1_000L
        private const val AUDIO_CACHE_MS = 5_000L
        private const val ERROR_GATT_WRITE_REQUEST_BUSY = 201
        private const val SCAN_PERMISSION_DENIED = -1
        private const val ADVERTISE_PERMISSION_DENIED = -1
        private const val SCAN_CONFIGURATION_REJECTED = -2
        private const val ADVERTISE_CONFIGURATION_REJECTED = -2
        private const val ATT_INSUFFICIENT_RESOURCES = 0x11
        private const val L2CAP_OPEN_RETRIES = 5
        private const val L2CAP_OPEN_RETRY_MS = 200L
        private val HIDDEN_LOCAL_ADDRESS = byteArrayOf(2, 0, 0, 0, 0, 0)
        val PRNS_SERVICE: UUID = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e3")
        val COLUMBA_TX: UUID = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e4")
        val COLUMBA_RX: UUID = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e5")
        val COLUMBA_IDENTITY: UUID = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e6")
        val NATIVE_CONTROL: UUID = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e7")
        val NATIVE_DATA: UUID = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e8")
        val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
        private const val COLUMBA_IDENTITY_LEN = 16
    }

    private val clientByAddr = ConcurrentHashMap<String, Int>()
    private val linkedConnIds = ConcurrentHashMap.newKeySet<Int>()
}
