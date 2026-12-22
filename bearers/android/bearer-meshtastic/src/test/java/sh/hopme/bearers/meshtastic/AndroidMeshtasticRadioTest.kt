package sh.hopme.bearers.meshtastic

import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanResult
import android.content.Context
import android.content.Intent
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.shadow.api.Shadow
import org.robolectric.annotation.LooperMode
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@LooperMode(LooperMode.Mode.PAUSED)
class AndroidMeshtasticRadioTest {
    @Test fun obsoleteSessionWriteIsDiscardedAtRadioBoundary() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        var writes = 0
        val port = object : MeshRadioPort {
            override fun write(bytes: ByteArray): Boolean { writes++; return true }
            override fun read(): Boolean = true
            override fun schedule(delayMs: Long, action: () -> Unit) {}
            override fun received(bytes: ByteArray) {}
            override fun failed() {}
        }
        val radio = AndroidMeshtasticRadio(context)
        radio.setSessionForTest(2, MeshRadioSession(port))
        val config = MeshtasticProto.encodeWantConfig(7)
        radio.sendToRadio(config, 1)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, writes)
        radio.sendToRadio(config, 2)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, writes)
    }

    @Test fun inventoryFailureDoesNotDisconnectExistingGatt() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        var requests = 0
        val radio = AndroidMeshtasticRadio(context, requestMtu = { requests++; true })
        val gatt = Shadow.newInstanceOf(BluetoothGatt::class.java)
        radio.primeGattForTest(gatt)
        radio.scanCallbackForTest(true).onScanFailed(1)
        shadowOf(Looper.getMainLooper()).idle()
        radio.gattCallbackForTest().onConnectionStateChange(gatt, BluetoothGatt.GATT_SUCCESS, BluetoothProfile.STATE_CONNECTED)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, requests)
    }

    @Test fun scannerPowerRaceWaitsForNextPowerEvent() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val adapter = BluetoothAdapter.getDefaultAdapter()
        adapter.enable()
        var starts = 0
        var attempts = 0
        val radio = AndroidMeshtasticRadio(context,
            startScanner = { _, _, _, _ -> starts++; if (starts == 1) throw IllegalStateException("powered off") },
            connectDevice = { _, _, _ -> attempts++; null })
        radio.requireBonded = false
        radio.start(); shadowOf(Looper.getMainLooper()).idle()
        radio.setRadio("11:22:33:44:55:66")
        assertEquals(1, starts)
        context.sendBroadcast(Intent(BluetoothAdapter.ACTION_STATE_CHANGED))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(2, starts)
        assertEquals(0, attempts)
        radio.stop(); shadowOf(Looper.getMainLooper()).idle()
    }

    @Test fun scanStopPowerRaceDoesNotConnect() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val adapter = BluetoothAdapter.getDefaultAdapter()
        adapter.enable()
        var attempts = 0
        val radio = AndroidMeshtasticRadio(context,
            stopScanner = { _, _ -> throw IllegalStateException("powered off") },
            connectDevice = { _, _, _ -> attempts++; null })
        radio.requireBonded = false
        radio.start(); shadowOf(Looper.getMainLooper()).idle()
        val address = "11:22:33:44:55:66"
        radio.setRadio(address)
        val result = ScanResult(adapter.getRemoteDevice(address), null, -40, 0)
        radio.scanCallbackForTest(false).onScanResult(0, result)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, attempts)
        radio.stop(); shadowOf(Looper.getMainLooper()).idle()
    }

    @Test fun scanStopPermissionFailureNeverCallsConnect() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val adapter = BluetoothAdapter.getDefaultAdapter()
        adapter.enable()
        var stops = 0
        var attempts = 0
        val radio = AndroidMeshtasticRadio(context,
            stopScanner = { _, _ -> stops++; throw SecurityException("denied") },
            connectDevice = { _, _, _ -> attempts++; null })
        radio.requireBonded = false
        radio.start(); shadowOf(Looper.getMainLooper()).idle()
        val address = "11:22:33:44:55:66"
        radio.setRadio(address)
        val result = ScanResult(adapter.getRemoteDevice(address), null, -40, 0)
        radio.scanCallbackForTest(false).onScanResult(0, result)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, stops)
        assertEquals(0, attempts)
        radio.stop(); shadowOf(Looper.getMainLooper()).idle()
    }

    @Test fun permissionFailureStopsLaterDiscovery() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        var attempts = 0
        val radio = AndroidMeshtasticRadio(context) { _, _, _ -> attempts++; throw SecurityException("denied") }
        radio.requireBonded = false
        radio.start(); shadowOf(Looper.getMainLooper()).idle()
        val address = "11:22:33:44:55:66"
        radio.setRadio(address)
        val device = BluetoothAdapter.getDefaultAdapter().getRemoteDevice(address)
        val result = ScanResult(device, null, -40, 0)
        radio.scanCallbackForTest(false).onScanResult(0, result)
        shadowOf(Looper.getMainLooper()).idle()
        radio.scanCallbackForTest(false).onScanResult(0, result)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, attempts)
        radio.stop(); shadowOf(Looper.getMainLooper()).idle()
    }

    @Test fun adapterPowerCycleRetiresOldScanAndAllowsNewDiscovery() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        var attempts = 0
        val radio = AndroidMeshtasticRadio(context) { _, _, _ -> attempts++; null }
        radio.requireBonded = false
        radio.start(); shadowOf(Looper.getMainLooper()).idle()
        val adapter = BluetoothAdapter.getDefaultAdapter()
        val address = "11:22:33:44:55:66"
        radio.setRadio(address)
        val old = radio.scanCallbackForTest(false)
        adapter.disable()
        context.sendBroadcast(Intent(BluetoothAdapter.ACTION_STATE_CHANGED))
        shadowOf(Looper.getMainLooper()).idle()
        val result = ScanResult(adapter.getRemoteDevice(address), null, -40, 0)
        old.onScanResult(0, result)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, attempts)
        adapter.enable()
        context.sendBroadcast(Intent(BluetoothAdapter.ACTION_STATE_CHANGED))
        shadowOf(Looper.getMainLooper()).idle()
        radio.scanCallbackForTest(false).onScanResult(0, result)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, attempts)
        radio.stop(); shadowOf(Looper.getMainLooper()).idle()
    }

    @Test fun unsolicitedAndDuplicateGattCallbacksCannotAdvanceSetup() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        var mtuRequests = 0
        var discoveries = 0
        val radio = AndroidMeshtasticRadio(context,
            requestMtu = { mtuRequests++; true },
            discoverServices = { discoveries++; true })
        val gatt = Shadow.newInstanceOf(BluetoothGatt::class.java)
        radio.primeGattForTest(gatt)
        val callback = radio.gattCallbackForTest()
        callback.onMtuChanged(gatt, 512, BluetoothGatt.GATT_SUCCESS)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, mtuRequests)
        assertEquals(0, discoveries)
        callback.onConnectionStateChange(gatt, BluetoothGatt.GATT_SUCCESS, BluetoothProfile.STATE_CONNECTED)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, mtuRequests)
        callback.onMtuChanged(gatt, 512, BluetoothGatt.GATT_SUCCESS)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, discoveries)
        callback.onMtuChanged(gatt, 512, BluetoothGatt.GATT_SUCCESS)
        callback.onConnectionStateChange(gatt, BluetoothGatt.GATT_SUCCESS, BluetoothProfile.STATE_CONNECTED)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, mtuRequests)
        assertEquals(1, discoveries)
        var connects = 0
        radio.onConnect = { connects++ }
        val descriptor = BluetoothGattDescriptor(UUID.fromString("00002902-0000-1000-8000-00805f9b34fb"), 0)
        callback.onDescriptorWrite(gatt, descriptor, BluetoothGatt.GATT_SUCCESS)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, connects)
        radio.primeDescriptorForTest()
        callback.onDescriptorWrite(gatt, descriptor, BluetoothGatt.GATT_SUCCESS)
        callback.onDescriptorWrite(gatt, descriptor, BluetoothGatt.GATT_SUCCESS)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, connects)
    }

    @Test fun discoveryCannotBypassReconnectBackoff() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        var attempts = 0
        val radio = AndroidMeshtasticRadio(context) { _, _, _ -> attempts++; null }
        radio.requireBonded = false
        radio.start(); shadowOf(Looper.getMainLooper()).idle()
        val address = "11:22:33:44:55:66"
        radio.setRadio(address)
        radio.holdRetryForTest(60_000)
        val result = ScanResult(BluetoothAdapter.getDefaultAdapter().getRemoteDevice(address), null, -40, 0)
        radio.scanCallbackForTest(false).onScanResult(0, result)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, attempts)
        radio.stop(); shadowOf(Looper.getMainLooper()).idle()
    }

    @Test fun queuedDiscoveryCannotConnectAfterSelectionIsClearedOrChanged() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        var attempts = 0
        val radio = AndroidMeshtasticRadio(context) { _, _, _ -> attempts++; null }
        radio.requireBonded = false
        radio.start(); shadowOf(Looper.getMainLooper()).idle()
        val address = "11:22:33:44:55:66"
        val device = BluetoothAdapter.getDefaultAdapter().getRemoteDevice(address)
        val result = ScanResult(device, null, -40, 0)
        radio.setRadio(address)
        val old = radio.scanCallbackForTest(false)
        old.onScanResult(0, result)
        radio.setRadio(null)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, attempts)
        radio.setRadio(address)
        val stale = radio.scanCallbackForTest(false)
        stale.onScanResult(0, result)
        radio.setRadio("AA:BB:CC:DD:EE:FF")
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, attempts)
        radio.setRadio(address)
        radio.scanCallbackForTest(false).onScanResult(0, result)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, attempts)
        radio.stop(); shadowOf(Looper.getMainLooper()).idle()
    }
}
