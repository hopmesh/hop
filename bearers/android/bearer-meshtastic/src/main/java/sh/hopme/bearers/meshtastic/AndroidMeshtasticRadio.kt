package sh.hopme.bearers.meshtastic

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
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
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import java.util.UUID
import java.util.concurrent.CompletableFuture

/** The Bluetooth adapter runs every operation and callback on one handler. */
@SuppressLint("MissingPermission")
internal class AndroidMeshtasticRadio(private val context: Context) : MeshtasticRadio {
    override var onConnect: (() -> Unit)? = null
    override var onDisconnect: (() -> Unit)? = null
    override var onFromRadio: ((ByteArray) -> Unit)? = null
    var trustedAddress: String? = null
    var requireBonded = true

    private val handler = Handler(Looper.getMainLooper())
    private val serviceUuid = UUID.fromString("6ba1b218-15a8-461f-9fa8-5dcae273eafd")
    private val toUuid = UUID.fromString("f75c76d2-129e-4dad-a1dd-7866124401e7")
    private val fromUuid = UUID.fromString("2c55e69e-4993-11ed-b878-0242ac120002")
    private val notifyUuid = UUID.fromString("ed9da18c-a800-4f66-a670-aa7547e34453")
    private val cccdUuid = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    private val adapter: BluetoothAdapter? get() =
        (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
    private var running = false
    private var scanning = false
    private var gatt: BluetoothGatt? = null
    private var toRadio: BluetoothGattCharacteristic? = null
    private var fromRadio: BluetoothGattCharacteristic? = null
    private var session: MeshRadioSession? = null
    private var retryMs = 1000L
    private var generation = 0
    private var scanFuture: CompletableFuture<List<MeshtasticRadioInfo>>? = null
    private val found = LinkedHashMap<String, MeshtasticRadioInfo>()

    override fun start() = handler.post { running = true; beginScan() }.let { Unit }
    override fun stop() = handler.post {
        running = false
        generation++
        stopScan()
        disconnect(false)
    }.let { Unit }

    override fun setRadio(id: String?) = handler.post {
        if (trustedAddress != id) {
            trustedAddress = id
            generation++
            stopScan()
            disconnect(true)
            retryMs = 1000
            beginScan()
        }
    }.let { Unit }

    override fun scan(timeoutMs: Long): CompletableFuture<List<MeshtasticRadioInfo>> {
        val future = CompletableFuture<List<MeshtasticRadioInfo>>()
        handler.post {
            if (scanFuture != null || timeoutMs <= 0) {
                future.completeExceptionally(IllegalArgumentException("scan already active or invalid timeout"))
                return@post
            }
            found.clear()
            scanFuture = future
            stopScan()
            beginScan()
            handler.postDelayed({
                if (scanFuture === future) {
                    stopScan()
                    scanFuture = null
                    future.complete(found.values.toList())
                    beginScan()
                }
            }, timeoutMs)
        }
        return future
    }

    override fun sendToRadio(bytes: ByteArray) = handler.post {
        val reader = ProtoReader(bytes)
        val tag = reader.readTag()
        val nonce = if (tag == (3 to 0)) reader.readVarint() else null
        session?.send(bytes, nonce)
    }.let { Unit }

    private inline fun safe(action: () -> Unit) {
        try { action() } catch (e: SecurityException) {
            running = false
            generation++
            scanning = false
            session?.close(); session = null
            try { gatt?.close() } catch (_: SecurityException) {}
            gatt = null; toRadio = null; fromRadio = null
            scanFuture?.completeExceptionally(e); scanFuture = null
            onDisconnect?.invoke()
        }
    }

    private fun beginScan(): Unit = safe {
        if (scanning || gatt != null || (scanFuture == null && (!running || trustedAddress == null))) return@safe
        val scanner = adapter?.bluetoothLeScanner
        if (scanner == null) {
            if (running || scanFuture != null) {
                val token = generation
                handler.postDelayed({ if (token == generation) beginScan() }, 1000)
            }
            return@safe
        }
        val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(serviceUuid)).build()
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
        scanner.startScan(listOf(filter), settings, scanCallback)
        scanning = true
    }

    private fun stopScan(): Unit = safe {
        if (scanning) adapter?.bluetoothLeScanner?.stopScan(scanCallback)
        scanning = false
    }

    private fun disconnect(report: Boolean): Unit = safe {
        val old = gatt
        gatt = null
        session?.close(); session = null
        toRadio = null; fromRadio = null
        if (old != null) {
            old.disconnect()
            old.close()
            if (report) onDisconnect?.invoke()
        }
    }

    private fun retry() {
        disconnect(true)
        if (!running || trustedAddress == null) return
        val token = ++generation
        val delay = retryMs
        retryMs = (retryMs * 2).coerceAtMost(30_000)
        handler.postDelayed({ if (token == generation) beginScan() }, delay)
    }

    private val scanCallback: ScanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            handler.post { safe {
                val device = result.device
                val id = device.address
                val bonded = device.bondState == BluetoothDevice.BOND_BONDED
                if (scanFuture != null) {
                    found[id] = MeshtasticRadioInfo(id, device.name ?: result.scanRecord?.deviceName, bonded)
                    return@safe
                }
                if (!running || gatt != null || !id.equals(trustedAddress, ignoreCase = true) || (requireBonded && !bonded)) return@safe
                stopScan()
                gatt = device.connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
                if (gatt == null) retry()
            } }
        }
        override fun onScanFailed(errorCode: Int) { handler.post { scanning = false; retry() } }
    }

    private fun installSession() {
        session = MeshRadioSession(object : MeshRadioPort {
            override fun write(bytes: ByteArray): Boolean {
                val g = gatt ?: return false
                val ch = toRadio ?: return false
                @Suppress("DEPRECATION")
                return try { ch.value = bytes; g.writeCharacteristic(ch) } catch (_: SecurityException) { safe { throw SecurityException() }; false }
            }
            override fun read(): Boolean {
                val g = gatt ?: return false
                val ch = fromRadio ?: return false
                return try { g.readCharacteristic(ch) } catch (_: SecurityException) { safe { throw SecurityException() }; false }
            }
            override fun schedule(delayMs: Long, action: () -> Unit) { handler.postDelayed(action, delayMs) }
            override fun received(bytes: ByteArray) {
                if (MeshtasticProto.decodeFromRadio(bytes) is MeshInbound.ConfigComplete) retryMs = 1000
                onFromRadio?.invoke(bytes)
            }
            override fun failed() { retry() }
        })
        onConnect?.invoke()
    }

    private val gattCallback: BluetoothGattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) { handler.post { safe {
            if (g !== gatt) return@safe
            if (status != BluetoothGatt.GATT_SUCCESS || newState == BluetoothProfile.STATE_DISCONNECTED) { retry(); return@safe }
            if (newState == BluetoothProfile.STATE_CONNECTED && !g.requestMtu(512)) retry()
        } } }
        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) { handler.post { safe {
            if (g === gatt && (status != BluetoothGatt.GATT_SUCCESS || !g.discoverServices())) retry()
        } } }
        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) { handler.post { safe {
            if (g !== gatt) return@safe
            val service = if (status == BluetoothGatt.GATT_SUCCESS) g.getService(serviceUuid) else null
            toRadio = service?.getCharacteristic(toUuid)
            fromRadio = service?.getCharacteristic(fromUuid)
            val notify = service?.getCharacteristic(notifyUuid)
            val descriptor = notify?.getDescriptor(cccdUuid)
            if (toRadio == null || fromRadio == null || notify == null || descriptor == null || !g.setCharacteristicNotification(notify, true)) { retry(); return@safe }
            @Suppress("DEPRECATION")
            descriptor.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            @Suppress("DEPRECATION")
            if (!g.writeDescriptor(descriptor)) retry()
        } } }
        override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) { handler.post {
            if (g === gatt && descriptor.uuid == cccdUuid) {
                if (status == BluetoothGatt.GATT_SUCCESS) installSession() else retry()
            }
        } }
        override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) { handler.post {
            if (g === gatt && ch.uuid == toUuid) session?.written(status == BluetoothGatt.GATT_SUCCESS)
        } }
        @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic) { handler.post {
            if (g === gatt && ch.uuid == notifyUuid) session?.notification()
        } }
        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray) = onCharacteristicChanged(g, ch)
        @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
        override fun onCharacteristicRead(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            @Suppress("DEPRECATION") val value = ch.value?.clone()
            handler.post { if (g === gatt && ch.uuid == fromUuid) session?.readComplete(value, status == BluetoothGatt.GATT_SUCCESS) }
        }
        override fun onCharacteristicRead(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray, status: Int) {
            val copy = value.clone()
            handler.post { if (g === gatt && ch.uuid == fromUuid) session?.readComplete(copy, status == BluetoothGatt.GATT_SUCCESS) }
        }
    }
}
