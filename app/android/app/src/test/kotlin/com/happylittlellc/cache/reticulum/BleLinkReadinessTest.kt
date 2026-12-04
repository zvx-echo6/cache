package com.happylittlellc.cache.reticulum

import android.bluetooth.*
import java.lang.reflect.Proxy
import java.util.UUID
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

/** Delays only the platform completion; all startup decisions run through BleLink's real callback. */
@Implements(BluetoothGatt::class)
class DelayedGattShadow : ShadowBluetoothGatt() {
    val writes = mutableListOf<BluetoothGattDescriptor>()
    val characteristicWrites = mutableListOf<UUID>()
    var rejectWrite = false
    @Implementation
    public override fun writeCharacteristic(characteristic: BluetoothGattCharacteristic, value: ByteArray, writeType: Int): Int {
        characteristicWrites.add(characteristic.uuid)
        return BluetoothGatt.GATT_SUCCESS
    }
    @Implementation
    public override fun readCharacteristic(characteristic: BluetoothGattCharacteristic): Boolean = true
    @Implementation
    public override fun writeDescriptor(descriptor: BluetoothGattDescriptor, value: ByteArray): Int {
        writes.add(descriptor)
        return if (rejectWrite) BluetoothGatt.GATT_FAILURE else BluetoothGatt.GATT_SUCCESS
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], shadows = [DelayedGattShadow::class])
class BleLinkReadinessTest {
    private val serviceId = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e3")
    private val controlId = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e7")
    private val dataId = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e8")
    private val columbaTxId = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e4")
    private val columbaRxId = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e5")
    private val columbaIdentityId = UUID.fromString("37145b00-442d-4a94-917f-8f42c5da28e6")
    private val cccdId = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    private val admitted = mutableListOf<Int>()
    private val disconnected = mutableListOf<Int>()
    private val bridge = Proxy.newProxyInstance(BleBridge::class.java.classLoader, arrayOf(BleBridge::class.java)) { _, method, args ->
        when (method.name) {
            "nativeBlePeerCapacity" -> 16
            "nativeBleLinkUp", "nativeBleColumbaLinkUp" -> { admitted.add(args!![0] as Int); true }
            "nativeBleDisconnected" -> { disconnected.add(args!![0] as Int); null }
            else -> when (method.returnType) {
                java.lang.Boolean.TYPE -> false
                java.lang.Integer.TYPE -> 0
                java.lang.Long.TYPE -> 0L
                else -> null
            }
        }
    } as BleBridge
    private val owner = BleLink(RuntimeEnvironment.getApplication(), bridge).also {
        ReflectionHelpers.setField(it, "running", true)
        ReflectionHelpers.setField(it, "radioActive", true)
    }
    private data class Connection(
        val id: Int, val gatt: BluetoothGatt, val shadow: DelayedGattShadow,
        val callback: BluetoothGattCallback, val control: BluetoothGattCharacteristic,
        val data: BluetoothGattCharacteristic?, val state: GattState,
    )
    private fun characteristic(id: UUID, descriptor: Boolean) = BluetoothGattCharacteristic(
        id, BluetoothGattCharacteristic.PROPERTY_NOTIFY, BluetoothGattCharacteristic.PERMISSION_READ,
    ).also { if (descriptor) it.addDescriptor(BluetoothGattDescriptor(cccdId, BluetoothGattDescriptor.PERMISSION_WRITE)) }
    private fun connect(id: Int = 1, data: Boolean = true, dataCccd: Boolean = true,
                        controlCccd: Boolean = true, rejectRegistration: UUID? = null,
                        rejectWrite: Boolean = false, columba: Boolean = false): Connection {
        val address = "01:02:03:04:05:06"
        val protocol = Class.forName(BleLink::class.java.name + "$" + "BlePeerProtocol")
        val stateClass = Class.forName(BleLink::class.java.name + "$" + "LinkState")
        val constructor = stateClass.getDeclaredConstructor(Int::class.javaPrimitiveType, String::class.java, Boolean::class.javaPrimitiveType, protocol)
        constructor.isAccessible = true
        val link = constructor.newInstance(id, address, true, protocol.enumConstants!!.first())
        val state: GattState = ReflectionHelpers.getField(link, "gattState")
        state.beginStartup(0)
        assertTrue(state.beginServiceDiscovery())
        val device = RuntimeEnvironment.getApplication().getSystemService(BluetoothManager::class.java).adapter.getRemoteDevice(address)
        val gatt = ShadowBluetoothGatt.newInstance(device)
        val shadow = Shadow.extract<DelayedGattShadow>(gatt)
        val callbackMethod = BleLink::class.java.getDeclaredMethod("clientCallback", Int::class.javaPrimitiveType, String::class.java, stateClass)
        callbackMethod.isAccessible = true
        val callback = callbackMethod.invoke(owner, id, address, link) as BluetoothGattCallback
        ReflectionHelpers.setField(link, "clientGatt", gatt)
        ReflectionHelpers.getField<MutableMap<Int, Any>>(owner, "links")[id] = link
        val service = BluetoothGattService(serviceId, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        val control = characteristic(if (columba) columbaIdentityId else controlId, controlCccd)
        val dataCharacteristic = if (data) characteristic(if (columba) columbaTxId else dataId, dataCccd) else null
        if (columba) service.addCharacteristic(characteristic(columbaRxId, false))
        service.addCharacteristic(control)
        dataCharacteristic?.let(service::addCharacteristic)
        shadow.addDiscoverableService(service)
        shadow.setGattCallback(callback)
        if (rejectRegistration != controlId) shadow.allowCharacteristicNotification(control)
        if (dataCharacteristic != null && rejectRegistration != dataId) shadow.allowCharacteristicNotification(dataCharacteristic)
        shadow.rejectWrite = rejectWrite
        assertTrue(gatt.discoverServices())
        return Connection(id, gatt, shadow, callback, control, dataCharacteristic, state)
    }
    private fun Connection.complete(characteristic: BluetoothGattCharacteristic, status: Int = BluetoothGatt.GATT_SUCCESS) {
        callback.onDescriptorWrite(gatt, characteristic.getDescriptor(cccdId), status)
    }
    private fun Connection.assertTerminal() {
        assertFalse("failed startup must never admit a native link", admitted.contains(id))
        assertTrue("connection must close immediately", shadow.isClosed)
        assertFalse("closed state must fence late completions", state.markReady())
    }
    @Test fun missingDataCharacteristicTerminates() {
        val c = connect(data = false); c.complete(c.control); c.assertTerminal()
    }
    @Test fun missingDataCccdTerminatesWithoutAdmission() {
        val c = connect(dataCccd = false)
        c.complete(c.control)
        c.assertTerminal()
    }
    @Test fun missingControlCccdTerminates() { connect(controlCccd = false).assertTerminal() }
    @Test fun failedControlRegistrationTerminates() {
        val c = connect(rejectRegistration = controlId)
        c.complete(c.control); c.complete(c.data!!); c.assertTerminal()
    }
    @Test fun failedDataRegistrationTerminates() {
        val c = connect(rejectRegistration = dataId)
        c.complete(c.control); c.complete(c.data!!); c.assertTerminal()
    }
    @Test fun rejectedDescriptorSubmissionTerminates() { connect(rejectWrite = true).assertTerminal() }
    @Test fun failedControlDescriptorCompletionTerminates() {
        val c = connect(); c.complete(c.control, BluetoothGatt.GATT_FAILURE)
        c.complete(c.control)
        c.assertTerminal()
    }
    @Test fun failedDataDescriptorCompletionTerminates() {
        val c = connect(); c.complete(c.control); c.complete(c.data!!, BluetoothGatt.GATT_FAILURE)
        c.complete(c.data)
        c.assertTerminal()
    }
    @Test fun completeNativeProfileAdmitsExactlyOnceAfterDataCompletion() {
        val c = connect()
        assertTrue(admitted.isEmpty())
        assertEquals(listOf(controlId), c.shadow.writes.map { it.characteristic.uuid })
        c.complete(c.data!!)
        assertTrue("unsolicited DATA callback cannot complete CONTROL", admitted.isEmpty())
        c.complete(c.control)
        assertTrue(admitted.isEmpty())
        assertEquals(listOf(controlId, dataId), c.shadow.writes.map { it.characteristic.uuid })
        c.complete(c.data)
        c.complete(c.data)
        c.complete(c.control)
        assertEquals(listOf(1), admitted)
    }
    @Test fun columbaStillRequiresIdentityAndOnlyItsTxSubscription() {
        val c = connect(columba = true)
        assertTrue(admitted.isEmpty())
        assertTrue(c.shadow.writes.isEmpty())
        c.callback.onCharacteristicRead(c.gatt, c.control, ByteArray(16), BluetoothGatt.GATT_SUCCESS)
        assertTrue(admitted.isEmpty())
        assertEquals(listOf(columbaTxId), c.shadow.writes.map { it.characteristic.uuid })
        c.complete(c.data!!)
        c.complete(c.data)
        assertEquals(listOf(1), admitted)
    }
    @Test fun retiredCallbackCannotAdmitOrCloseReplacement() {
        val old = connect()
        old.complete(old.control, BluetoothGatt.GATT_FAILURE)
        val replacement = connect(id = 2)
        old.complete(old.control); old.complete(old.data!!)
        assertFalse(replacement.shadow.isClosed)
        replacement.complete(replacement.control); replacement.complete(replacement.data!!)
        assertEquals(listOf(2), admitted)
        assertFalse(disconnected.contains(2))
    }
    @Test fun currentServiceChangeRetiresReadyNativeHandles() {
        val c = connect()
        c.complete(c.control); c.complete(c.data!!)
        assertEquals(listOf(1), admitted)
        c.callback.onServiceChanged(c.gatt)
        assertTrue("changed service database must close the current GATT", c.shadow.isClosed)
        assertEquals(listOf(1), disconnected)
        assertFalse("retired handles cannot start another write", c.state.begin(
            PendingGattOperation(GattOperationKind.ClientWrite, controlId),
        ))
        c.callback.onServiceChanged(c.gatt)
        c.complete(c.control); c.complete(c.data)
        assertEquals("late callbacks must not readmit", listOf(1), admitted)
        assertEquals("teardown is once only", listOf(1), disconnected)
    }
    @Test fun nativeControlAndDataDispatchUseDiscoveredCharacteristics() {
        val c = connect()
        c.complete(c.control); c.complete(c.data!!)
        val link = ReflectionHelpers.getField<MutableMap<Int, Any>>(owner, "links")[c.id]!!
        fun send(method: String) {
            val dispatch = BleLink::class.java.getDeclaredMethod(method, link.javaClass, ByteArray::class.java)
            dispatch.isAccessible = true
            assertEquals("Accepted", dispatch.invoke(owner, link, byteArrayOf(1, 2, 3))?.toString())
        }
        send("deliverControl")
        c.callback.onCharacteristicWrite(c.gatt, c.control, BluetoothGatt.GATT_SUCCESS)
        send("deliverData")
        assertEquals(listOf(controlId, dataId), c.shadow.characteristicWrites)
        assertEquals(listOf(1), admitted)
    }
    @Test fun oldGattServiceChangePreservesReplacement() {
        val old = connect()
        old.complete(old.control); old.complete(old.data!!)
        val replacement = connect(id = 1)
        old.callback.onServiceChanged(old.gatt)
        assertFalse("old GATT callback must not close replacement", replacement.shadow.isClosed)
        assertTrue(disconnected.isEmpty())
        replacement.complete(replacement.control); replacement.complete(replacement.data!!)
        assertEquals(listOf(1, 1), admitted)
        replacement.callback.onServiceChanged(replacement.gatt)
        assertTrue(replacement.shadow.isClosed)
        assertEquals(listOf(1), disconnected)
    }
}
