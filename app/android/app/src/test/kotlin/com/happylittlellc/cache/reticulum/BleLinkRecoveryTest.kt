package com.happylittlellc.cache.reticulum

import android.bluetooth.*
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.ScanCallback
import java.lang.reflect.Proxy
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadow.api.Shadow
import org.robolectric.shadows.ShadowBluetoothGatt
import org.robolectric.util.ReflectionHelpers

@Implements(BluetoothGatt::class)
class PendingConnectionGattShadow : ShadowBluetoothGatt() {
    @Implementation
    public override fun requestMtu(mtu: Int): Boolean = true
}

/** Exercise the production dial/callback/maintenance paths; no wall-clock sleeps or radios. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], shadows = [PendingConnectionGattShadow::class])
class BleLinkRecoveryTest {
    private val app: android.app.Application = RuntimeEnvironment.getApplication()
    private val adapter = app.getSystemService(BluetoothManager::class.java).adapter
    private val firstDevice = adapter.getRemoteDevice("01:02:03:04:05:06")
    private val secondDevice = adapter.getRemoteDevice("01:02:03:04:05:07")
    private var clock = 0L
    private var failedDials = 0
    private val disconnected = mutableListOf<Int>()
    private val bridge = Proxy.newProxyInstance(BleBridge::class.java.classLoader, arrayOf(BleBridge::class.java)) { _, method, args ->
        when (method.name) {
            "nativeBlePeerCapacity" -> 16
            "nativeBleDialFailed" -> { failedDials++; true }
            "nativeBleDisconnected" -> { disconnected.add(args!![0] as Int); null }
            else -> when (method.returnType) {
                java.lang.Boolean.TYPE -> false
                java.lang.Integer.TYPE -> 0
                java.lang.Long.TYPE -> 0L
                else -> null
            }
        }
    } as BleBridge
    private data class Opened(val gatt: BluetoothGatt, val callback: BluetoothGattCallback) {
        val shadow get() = Shadow.extract<PendingConnectionGattShadow>(gatt)
    }
    private val opened = mutableListOf<Opened>()
    private fun pending(device: BluetoothDevice, callback: BluetoothGattCallback): BluetoothGatt {
        val gatt = ShadowBluetoothGatt.newInstance(device)
        Shadow.extract<PendingConnectionGattShadow>(gatt).setGattCallback(callback)
        opened.add(Opened(gatt, callback))
        return gatt
    }
    private var open: (BluetoothDevice, BluetoothGattCallback) -> BluetoothGatt? = ::pending
    private val owner = BleLink(app, bridge, { clock }, { device, callback -> open(device, callback) }).also {
        ReflectionHelpers.setField(it, "running", true)
        ReflectionHelpers.setField(it, "radioActive", true)
    }
    private fun dial(device: BluetoothDevice = firstDevice) {
        BleLink::class.java.getDeclaredMethod("startClientDial", BluetoothDevice::class.java).also {
            it.isAccessible = true
        }.invoke(owner, device)
    }
    private fun maintain() {
        BleLink::class.java.getDeclaredMethod("maintainRadio").also { it.isAccessible = true }.invoke(owner)
    }
    private fun reservations(): Map<String, Int> = ReflectionHelpers.getField(owner, "clientByAddr")
    private fun links(): MutableMap<Int, Any> = ReflectionHelpers.getField(owner, "links")

    @Test fun missingInitialCallbackTimesOutAndLateOldCallbacksPreserveTheReplacement() {
        dial()
        val old = opened.single()
        assertSame("retain connectGatt's returned handle before any callback", old.gatt,
            ReflectionHelpers.getField<BluetoothGatt>(links().values.single(), "clientGatt"))
        clock = 7_999
        maintain()
        assertFalse(old.shadow.isClosed)
        clock = 8_000
        maintain()
        assertTrue(old.shadow.isClosed)
        assertTrue(reservations().isEmpty())
        assertEquals(1, failedDials)
        dial()
        val replacement = opened.last()
        val currentReservation = reservations().toMap()
        old.callback.onConnectionStateChange(old.gatt, BluetoothGatt.GATT_SUCCESS, BluetoothProfile.STATE_CONNECTED)
        old.callback.onConnectionStateChange(old.gatt, BluetoothGatt.GATT_FAILURE, BluetoothProfile.STATE_DISCONNECTED)
        assertEquals(currentReservation, reservations())
        assertFalse(replacement.shadow.isClosed)
        assertEquals("old callback must not fail the next attempt", 1, failedDials)
        assertEquals(listOf(1), disconnected)
    }

    @Test fun connectionHasItsOwnBudgetAndDuplicateCallbacksCannotRenewReadiness() {
        dial()
        val connection = opened.single()
        clock = 7_900
        connection.callback.onConnectionStateChange(connection.gatt, BluetoothGatt.GATT_SUCCESS, BluetoothProfile.STATE_CONNECTED)
        clock = 8_000
        maintain()
        assertFalse("connected phase preserves the existing eight-second readiness budget", connection.shadow.isClosed)
        clock = 15_899
        connection.callback.onConnectionStateChange(connection.gatt, BluetoothGatt.GATT_SUCCESS, BluetoothProfile.STATE_CONNECTED)
        maintain()
        assertFalse(connection.shadow.isClosed)
        clock = 15_900
        maintain()
        assertTrue(connection.shadow.isClosed)
        assertTrue(reservations().isEmpty())
    }

    @Test fun lateInitialConnectedCallbackIsRejectedEvenBeforeMaintenanceRuns() {
        dial()
        val connection = opened.single()
        clock = 8_000
        connection.callback.onConnectionStateChange(connection.gatt, BluetoothGatt.GATT_SUCCESS, BluetoothProfile.STATE_CONNECTED)
        assertTrue("expired initial attempt cannot obtain a new readiness budget", connection.shadow.isClosed)
        assertTrue(reservations().isEmpty())
        assertTrue(links().isEmpty())
        assertEquals(1, failedDials)
    }

    @Test fun nullAndThrownConnectionRequestsReleaseOnlyTheirOwnReservation() {
        dial(secondDevice)
        val unaffected = opened.single()
        open = { _, _ -> null }
        dial()
        assertFalse(reservations().containsKey(firstDevice.address))
        assertTrue(reservations().containsKey(secondDevice.address))
        open = { _, _ -> throw IllegalStateException("platform refused request") }
        dial()
        assertFalse(reservations().containsKey(firstDevice.address))
        assertFalse(unaffected.shadow.isClosed)
        assertEquals(2, failedDials)
        open = ::pending
        dial()
        assertEquals(2, reservations().size)
    }

    @Test fun synchronousFailureBeforeConnectReturnsCannotResurrectItsHandle() {
        open = { device, callback ->
            pending(device, callback).also {
                callback.onConnectionStateChange(it, BluetoothGatt.GATT_FAILURE, BluetoothProfile.STATE_DISCONNECTED)
            }
        }
        dial()
        assertTrue(opened.single().shadow.isClosed)
        assertTrue(reservations().isEmpty())
        assertEquals(1, failedDials)
        assertEquals(listOf(1), disconnected)
        open = ::pending
        dial()
        assertEquals(1, reservations().size)
    }

    @Test fun handleReturnedAfterDeadlineIsClosedWithoutRestoringTheAttempt() {
        open = { device, callback ->
            pending(device, callback).also {
                clock = 8_000
                maintain()
            }
        }
        dial()
        assertTrue(opened.single().shadow.isClosed)
        assertTrue(reservations().isEmpty())
        assertTrue(links().isEmpty())
        assertEquals(1, failedDials)
    }

    @Test fun asynchronousScanFailureRetriesOnlyTheFailedRegistration() {
        val state = ReflectionHelpers.getField<BleStartRetry>(owner, "scanStarts")
        ReflectionHelpers.setField(owner, "scanningWanted", true)
        val first = state.begin(clock)!!
        val callback = newScanCallback(first)
        state.started(first)
        dial()
        val connection = opened.single()
        callback.onScanFailed(ScanCallback.SCAN_FAILED_INTERNAL_ERROR)
        assertFalse(owner.isRadioActive())
        assertNull(ReflectionHelpers.getField<Any?>(owner, "scanner"))
        assertNull(state.begin(9_999))
        clock = 10_000
        val next = state.begin(clock)!!
        state.started(next)
        callback.onScanFailed(ScanCallback.SCAN_FAILED_FEATURE_UNSUPPORTED)
        assertTrue("old failure cannot poison replacement registration", state.isStarted())
        assertFalse(connection.shadow.isClosed)
        assertTrue(disconnected.isEmpty())
    }

    @Test fun advertisementFailureDoesNotRestartScanningOrRetireAnExistingPeer() {
        val scan = ReflectionHelpers.getField<BleStartRetry>(owner, "scanStarts")
        val advertising = ReflectionHelpers.getField<BleStartRetry>(owner, "advertisingStarts")
        ReflectionHelpers.setField(owner, "scanningWanted", true)
        ReflectionHelpers.setField(owner, "advertisingWanted", true)
        scan.started(scan.begin(0)!!)
        val old = advertising.begin(0)!!
        val callback = newAdvertiseCallback(old)
        callback.onStartSuccess(AdvertiseSettings.Builder().build())
        dial()
        val connection = opened.single()
        callback.onStartFailure(AdvertiseCallback.ADVERTISE_FAILED_INTERNAL_ERROR)
        assertFalse(owner.isRadioActive())
        assertTrue(scan.isStarted())
        assertFalse(connection.shadow.isClosed)
        clock = 5_000
        val next = advertising.begin(clock)!!
        newAdvertiseCallback(next).onStartSuccess(AdvertiseSettings.Builder().build())
        callback.onStartFailure(AdvertiseCallback.ADVERTISE_FAILED_FEATURE_UNSUPPORTED)
        assertTrue(owner.isRadioActive())
        assertTrue(disconnected.isEmpty())
    }

    @Test fun platformScanThrottleAndUnsupportedFailuresUseDifferentRetryPolicies() {
        val state = ReflectionHelpers.getField<BleStartRetry>(owner, "scanStarts")
        newScanCallback(state.begin(0)!!).onScanFailed(ScanCallback.SCAN_FAILED_SCANNING_TOO_FREQUENTLY)
        assertNull(state.begin(59_999))
        clock = 60_000
        newScanCallback(state.begin(clock)!!).onScanFailed(ScanCallback.SCAN_FAILED_FEATURE_UNSUPPORTED)
        assertNull("unsupported scans must not retry every maintenance tick", state.begin(600_000))
    }

    @Test fun invalidAdvertisingDataDoesNotEnterAnAutomaticRetryLoop() {
        val state = ReflectionHelpers.getField<BleStartRetry>(owner, "advertisingStarts")
        newAdvertiseCallback(state.begin(0)!!).onStartFailure(AdvertiseCallback.ADVERTISE_FAILED_DATA_TOO_LARGE)
        assertNull(state.begin(600_000))
    }

    @Test fun listenerDisconnectReleasesItsColumbaSubscriptionWithItsExactLink() {
        val protocol = Class.forName(BleLink::class.java.name + "$" + "BlePeerProtocol")
        val stateClass = Class.forName(BleLink::class.java.name + "$" + "LinkState")
        val constructor = stateClass.getDeclaredConstructor(Int::class.javaPrimitiveType,
            String::class.java, Boolean::class.javaPrimitiveType, protocol).also { it.isAccessible = true }
        val listener = constructor.newInstance(50, firstDevice.address, false,
            protocol.enumConstants!!.first { it.toString() == "Columba" })
        links()[50] = listener
        ReflectionHelpers.setField(listener, "central", firstDevice)
        val inbound = ReflectionHelpers.getField<MutableMap<String, Int>>(owner, "inboundByAddr")
        val subscriptions = ReflectionHelpers.getField<MutableMap<String, BluetoothDevice>>(owner, "columbaSubscribedCentrals")
        inbound[firstDevice.address] = 50
        subscriptions[firstDevice.address] = firstDevice
        ReflectionHelpers.getField<BluetoothGattServerCallback>(owner, "gattServerCallback")
            .onConnectionStateChange(firstDevice, BluetoothGatt.GATT_SUCCESS, BluetoothProfile.STATE_DISCONNECTED)
        assertTrue(inbound.isEmpty())
        assertTrue("closed listener must release its subscription capacity", subscriptions.isEmpty())
        assertTrue(links().isEmpty())
        assertEquals(listOf(50), disconnected)
        assertEquals(0, failedDials)
    }

    private fun newScanCallback(attempt: BleStartRetry.Attempt): ScanCallback =
        BleLink::class.java.getDeclaredMethod("newScanCallback", BleStartRetry.Attempt::class.java).let {
            it.isAccessible = true
            it.invoke(owner, attempt) as ScanCallback
        }
    private fun newAdvertiseCallback(attempt: BleStartRetry.Attempt): AdvertiseCallback =
        BleLink::class.java.getDeclaredMethod("newAdvertiseCallback", BleStartRetry.Attempt::class.java).let {
            it.isAccessible = true
            it.invoke(owner, attempt) as AdvertiseCallback
        }
}
