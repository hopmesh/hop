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
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.BroadcastReceiver
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.SystemClock
import java.util.concurrent.CountDownLatch
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import java.util.UUID
import java.util.concurrent.CompletableFuture

/** The Bluetooth adapter runs every operation and callback on one handler. */
@SuppressLint("MissingPermission")
internal class AndroidMeshtasticRadio(
    private val context: Context,
    private val requestMtu: (BluetoothGatt) -> Boolean = { it.requestMtu(512) },
    private val discoverServices: (BluetoothGatt) -> Boolean = { it.discoverServices() },
    private val startScanner: (BluetoothLeScanner, List<ScanFilter>, ScanSettings, ScanCallback) -> Unit =
        { scanner, filters, settings, callback -> scanner.startScan(filters, settings, callback) },
    private val stopScanner: (BluetoothLeScanner, ScanCallback) -> Unit = { scanner, callback -> scanner.stopScan(callback) },
    private val connectDevice: (Context, BluetoothDevice, BluetoothGattCallback) -> BluetoothGatt? =
        { context, device, callback -> device.connectGatt(context, false, callback, BluetoothDevice.TRANSPORT_LE) },
) : MeshtasticRadio {
    override var onConnect: ((Long) -> Unit)? = null
    override var onDisconnect: ((Long) -> Unit)? = null
    override var onFromRadio: ((Long, ByteArray) -> Unit)? = null
    private val selection = MeshRadioSelection()
    var trustedAddress: String?
        get() = selection.get()
        set(value) { selection.set(value) }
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
    private var scanSerial = 0L
    private var activeScanCallback: ScanCallback? = null
    private var receiverRegistered = false
    private var retryNotBeforeMs = 0L
    private var gatt: BluetoothGatt? = null
    private enum class Stage { IDLE, CONNECTING, MTU, DISCOVERY, DESCRIPTOR, READY }
    private var stage = Stage.IDLE
    private var toRadio: BluetoothGattCharacteristic? = null
    private var fromRadio: BluetoothGattCharacteristic? = null
    private var session: MeshRadioSession? = null
    private var sessionGeneration = 0L
    private var retryMs = 1000L
    private var generation = 0
    private var scanFuture: CompletableFuture<List<MeshtasticRadioInfo>>? = null
    private val found = LinkedHashMap<String, MeshtasticRadioInfo>()

    override fun start() = handler.post { safe {
        running = true
        if (!receiverRegistered) {
            val filter = IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED)
            if (Build.VERSION.SDK_INT >= 33) context.registerReceiver(powerReceiver, filter, Context.RECEIVER_EXPORTED)
            else @Suppress("DEPRECATION") context.registerReceiver(powerReceiver, filter)
            receiverRegistered = true
        }
        beginScan()
    } }.let { Unit }
    override fun stop() = handler.post {
        running = false
        generation++
        stopScan()
        disconnect(false)
        if (receiverRegistered) {
            context.unregisterReceiver(powerReceiver)
            receiverRegistered = false
        }
    }.let { Unit }

    override fun setRadio(id: String?) {
        if (!selection.set(id)) return
        val done = CountDownLatch(1)
        val apply = {
            try {
                generation++
                stopScan()
                disconnect(true)
                retryMs = 1000
                retryNotBeforeMs = 0
                beginScan()
            } finally { done.countDown() }
        }
        if (Looper.myLooper() == handler.looper) apply()
        else { handler.post(apply); done.await() }
    }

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

    override fun sendToRadio(bytes: ByteArray, generation: Long) = handler.post {
        if (generation != sessionGeneration) return@post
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
            onDisconnect?.invoke(sessionGeneration)
        }
    }

    private fun beginScan(): Unit = safe {
        if (scanning || (scanFuture == null && (gatt != null || !running || trustedAddress == null))) return@safe
        if (scanFuture == null && SystemClock.elapsedRealtime() < retryNotBeforeMs) return@safe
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
        val token = ++scanSerial
        val inventory = scanFuture != null
        val callback = makeScanCallback(token, inventory)
        activeScanCallback = callback
        try {
            startScanner(scanner, listOf(filter), settings, callback)
            scanning = true
        } catch (_: IllegalStateException) {
            activeScanCallback = null
            scanning = false
        }
    }

    private fun stopScan(): Boolean {
        val callback = activeScanCallback
        activeScanCallback = null
        scanSerial++
        return try {
            if (scanning && callback != null) adapter?.bluetoothLeScanner?.let { stopScanner(it, callback) }
            scanning = false
            true
        } catch (_: IllegalStateException) {
            scanning = false
            false
        } catch (e: SecurityException) {
            safe { throw e }
            false
        }
    }

    private fun disconnect(report: Boolean): Unit = safe {
        val old = gatt
        gatt = null
        stage = Stage.IDLE
        session?.close(); session = null
        toRadio = null; fromRadio = null
        if (old != null) {
            try { old.disconnect() } finally { old.close() }
            if (report) onDisconnect?.invoke(sessionGeneration)
        }
    }

    private fun retry() {
        disconnect(true)
        if (!running || trustedAddress == null) return
        val token = ++generation
        val delay = retryMs
        retryNotBeforeMs = SystemClock.elapsedRealtime() + delay
        retryMs = (retryMs * 2).coerceAtMost(30_000)
        handler.postDelayed({ if (token == generation) beginScan() }, delay)
    }

    private fun makeScanCallback(token: Long, inventory: Boolean): ScanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            handler.post { safe {
                if (token != scanSerial) return@safe
                val device = result.device
                val id = device.address
                val bonded = device.bondState == BluetoothDevice.BOND_BONDED
                if (inventory) {
                    if (scanFuture != null) found[id] = MeshtasticRadioInfo(id, device.name ?: result.scanRecord?.deviceName, bonded)
                    return@safe
                }
                if (!running || gatt != null || SystemClock.elapsedRealtime() < retryNotBeforeMs) return@safe
                selection.discovered(id, bonded, requireBonded, inventory) {
                    if (!stopScan() || !running) return@discovered
                    stage = Stage.CONNECTING
                    gatt = connectDevice(context, device, gattCallback)
                    if (gatt == null) retry()
                }
            } }
        }
        override fun onScanFailed(errorCode: Int) { handler.post {
            if (token != scanSerial) return@post
            scanning = false
            activeScanCallback = null
            if (inventory) {
                val future = scanFuture
                scanFuture = null
                future?.completeExceptionally(IllegalStateException("Bluetooth scan failed: $errorCode"))
                beginScan()
            } else if (running && gatt == null) retry()
        } }
    }

    internal fun scanCallbackForTest(inventory: Boolean): ScanCallback = makeScanCallback(++scanSerial, inventory)
    internal fun primeGattForTest(gatt: BluetoothGatt) { this.gatt = gatt; stage = Stage.CONNECTING }
    internal fun primeDescriptorForTest() { stage = Stage.DESCRIPTOR }
    internal fun gattCallbackForTest(): BluetoothGattCallback = gattCallback
    internal fun holdRetryForTest(delayMs: Long) { retryNotBeforeMs = SystemClock.elapsedRealtime() + delayMs }
    internal fun setSessionForTest(generation: Long, session: MeshRadioSession) {
        sessionGeneration = generation
        this.session = session
    }

    private val powerReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action != BluetoothAdapter.ACTION_STATE_CHANGED) return
            handler.post { safe {
                if (adapter?.isEnabled != true) {
                    stopScan()
                    if (gatt != null) retry()
                } else beginScan()
            } }
        }
    }

    private fun installSession() {
        val token = ++sessionGeneration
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
            override fun received(bytes: ByteArray) { onFromRadio?.invoke(token, bytes) }
            override fun configured() { retryMs = 1000 }
            override fun failed() { retry() }
        })
        onConnect?.invoke(token)
    }

    private val gattCallback: BluetoothGattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) { handler.post { safe {
            if (g !== gatt) return@safe
            if (status != BluetoothGatt.GATT_SUCCESS || newState == BluetoothProfile.STATE_DISCONNECTED) { retry(); return@safe }
            if (newState == BluetoothProfile.STATE_CONNECTED && stage == Stage.CONNECTING) {
                stage = Stage.MTU
                if (!requestMtu(g)) retry()
            }
        } } }
        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) { handler.post { safe {
            if (g !== gatt || stage != Stage.MTU) return@safe
            if (status != BluetoothGatt.GATT_SUCCESS) { retry(); return@safe }
            stage = Stage.DISCOVERY
            if (!discoverServices(g)) retry()
        } } }
        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) { handler.post { safe {
            if (g !== gatt || stage != Stage.DISCOVERY) return@safe
            val service = if (status == BluetoothGatt.GATT_SUCCESS) g.getService(serviceUuid) else null
            toRadio = service?.getCharacteristic(toUuid)
            fromRadio = service?.getCharacteristic(fromUuid)
            val notify = service?.getCharacteristic(notifyUuid)
            val descriptor = notify?.getDescriptor(cccdUuid)
            if (toRadio == null || fromRadio == null || notify == null || descriptor == null || !g.setCharacteristicNotification(notify, true)) { retry(); return@safe }
            stage = Stage.DESCRIPTOR
            @Suppress("DEPRECATION")
            descriptor.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            @Suppress("DEPRECATION")
            if (!g.writeDescriptor(descriptor)) retry()
        } } }
        override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) { handler.post {
            if (g === gatt && descriptor.uuid == cccdUuid && stage == Stage.DESCRIPTOR) {
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    stage = Stage.READY
                    installSession()
                } else retry()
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
