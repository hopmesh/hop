package sh.hopme.bearers.ble

import sh.hopme.Bearer
import sh.hopme.LinkId
import sh.hopme.HopRole
import sh.hopme.LinkSink
import sh.hopme.TAG
import sh.hopme.appInBackground
import sh.hopme.nodeIdGreater
import sh.hopme.toHex
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertisingSet
import android.bluetooth.le.AdvertisingSetCallback
import android.bluetooth.le.AdvertisingSetParameters
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Log
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

// BleBearer - the PROVEN dual-role BLE transport (ble-lab/SPEC.md §9), re-seamed behind the
// Bearer/LinkSink contract so the clean-room app and (later) the production app share ONE transport.
// This is the Android mirror of apple/HopBearers' BleBearer.swift: a re-seam of the old all-in-one
// Ble.kt, NOT a re-tune.
//
//   - KEPT IN THE TRANSPORT (unchanged behavior): 4-byte BE framing; the 1 Hz PING *as a keepalive*
//     that feeds the watchdog + STATUS counters; the adaptive liveness watchdog (DEAD_MS/DEAD_BG_MS)
//     + no-HELLO reaper; the HELLO identity handshake; one-pipe-per-peer dedup (linksByPeerId +
//     greater-nodeId keep rule); scan-mode downshift; the beacon cycler; and the Central redial logic
//     INCLUDING the addrToPeerId redial-storm suppression + backoff + scan throttle.
//
//   - LIFTED OUT TO THE CONSUMER: the per-second PROOF counters + `PROOF …` log line. Those now live
//     in the clean-room ProofSink (app module), which pings over DATA frames via Bearer.send. The
//     transport drives the sink: linkUp on HELLO, linkBytes on a DATA frame, linkDown on close. The
//     keepalive PING/PONG (0x02/0x03) frames stay transport-internal and NEVER surface as linkBytes.
//
// Grep the proof with:  adb logcat -s HOPLOG
//
// TAG, appInBackground, the ByteArray.toHex() helper, nodeIdGreater (the dial tiebreaker), and
// randomNodeId now live in :bearer-core - they are transport-neutral and shared with LAN/relay. This
// file imports them and keeps ONLY the BLE-specific constants + types below.

internal val SERVICE_UUID: ParcelUuid = ParcelUuid.fromString("7ED70001-3C2A-4F19-9B8E-1A2B3C4D5E6F")
internal val ENDPOINT_CHAR: UUID = UUID.fromString("7ED70002-3C2A-4F19-9B8E-1A2B3C4D5E6F")
internal const val MFG_ID = 0xFFFF

// iBeacon (Layer C) constants + payload builder - BEACON_UUID and iBeaconPayload() live in the
// Android-free BleBeacon.kt (like DialBackoff.kt / BleDedup.kt) so the pure iBeacon layout is
// unit-testable on a plain JVM; this file's facade initializes Android-typed top-level vals (ParcelUuid)
// that can't load under a stubbed android.jar. The const vals below stay here (they inline at use).
internal const val APPLE_COMPANY_ID = 0x004C
internal const val BEACON_CYCLE_MS = 300_000L   // ~5 min: floor for CoreLocation relaunch rate-limit
internal const val BEACON_EXIT_GAP_MS = 35_000L // > iOS ~30 s exit-debounce, so stop→start makes a clean enter
internal const val HEAL_INTERVAL_S = 30L        // F-12: peripheral self-heal cadence (re-arm listener/advertiser)
// android-07: a silently-wedged advertiser keeps its AdvertisingSet object (so startAdvertise()'s
// no-op guard never fires) but stops emitting - the documented post-restart invisibility. Periodically
// FORCE a stop+restart of the connectable advertiser so a wedged set is actively recycled. Kept coarse
// (few minutes) so it costs little battery and never disrupts a healthy advertiser for long.
internal const val ADV_PROBE_MS = 180_000L      // ~3 min: force-recycle the connectable advertiser
internal const val ADV_PROBE_GAP_MS = 1_500L    // brief stop→start gap so the controller drops the old set cleanly

// Reject a length prefix over the PROTOCOL's own cap (hop-core MAX_BUNDLE_WIRE_BYTES). Was 4 MiB
// with a comment claiming it matched LAN_MAX_FRAME; LAN is 1 MiB, so the claim was false and BLE
// accepted 4x what the core will ever decode. Pinned by tools/ble-backoff-parity.sh.
internal const val MAX_FRAME_BYTES = 1 shl 20

// R-02: cap on bytes queued for one link but not yet on the wire. Four max-size frames: enough to
// absorb a burst (a carrier-chunked message, a flood of adverts on link-up) without stalling, small
// enough that a peer which has stopped draining is detected in seconds rather than after the heap
// grows. Exceeding it closes the link, because a peer that cannot drain 4 MiB is not a usable link
// and the epidemic router will re-offer over another path.
internal const val MAX_TX_QUEUE_BYTES = 4L * (1 shl 20)
internal const val PING_MS = 1000L
internal const val DEAD_MS = 5000L
internal const val DEAD_BG_MS = 15_000L
internal const val REAP_MS = 3000L
internal const val MAX_DIALS = 2
internal const val DIAL_TIMEOUT_MS = 12_000L
internal const val LOST_MS = 30_000L
internal const val CLOSE_GATT_AFTER_L2CAP = false // R5: free GATT slot after L2CAP up - OEM-risky; verify before enabling
// R7 dial-backoff constants + math live in DialBackoff.kt (an Android-free file so they're unit-testable).

// Wire frame types (SPEC §4). DATA (0x10) is the consumer seam: Bearer.send wraps the consumer's
// application bytes in a DATA frame, and an inbound DATA frame is delivered via sink.linkBytes. The
// HELLO/PING/PONG types are the transport's own handshake + keepalive and never reach the consumer.
internal const val FRAME_HELLO = 0x01
internal const val FRAME_PING = 0x02
internal const val FRAME_PONG = 0x03
internal const val FRAME_DATA = 0x10

// ---- One L2CAP link over a BluetoothSocket: 4-byte BE framing, 1 Hz PING (keepalive),
//      adaptive liveness watchdog, 3 s half-open reaper. SPEC §4/§5/§8. ----
//
// DEVICE-BOUND SHELL: this class is only the BluetoothSocket + rx thread + keepalive ScheduledExecutor
// wiring. All the wire logic (framing, HELLO/PING/PONG/DATA dispatch, reaper/liveness deadlines) lives
// in the pure, unit-tested LinkProtocol (LinkProtocol.kt), which this drives over the socket's streams.
// The socket byte-I/O can only be exercised over a real BluetoothSocket, so this shell is covered by the
// on-device workflow, not JVM/Robolectric (see build.gradle.kts jacoco exclusions).
internal class Link(
    private val socket: BluetoothSocket,
    override val linkId: Long,                          // monotonic id minted by the bearer; the sink's key
    override val isDialer: Boolean,
    myId: ByteArray,
    onUp: (Link) -> Unit,
    onData: (Link, ByteArray) -> Unit,
    onClose: (Link) -> Unit,
) : BleLink {
    private val sched = Executors.newSingleThreadScheduledExecutor()
    private val proto = LinkProtocol(
        out = socket.outputStream,
        inp = socket.inputStream,
        linkId = linkId,
        isDialer = isDialer,
        myId = myId,
        onUp = { onUp(this) },
        onData = { b -> onData(this, b) },
        onClosed = {
            sched.shutdownNow()
            try { socket.close() } catch (_: IOException) {}
            onClose(this)
        },
    )

    override val peerId: ByteArray? get() = proto.peerId
    override val isSecured: Boolean get() = proto.secured
    override fun markSecured() { proto.secured = true }
    val up: Boolean get() = proto.up

    // §6: a link is "stable" once it has stayed UP for >= 30 s.
    fun stableUp(): Boolean = proto.stableUp()

    fun start() {
        proto.sendHello()
        thread(name = "l2cap-rx") { proto.runReadLoop() }
        // R-02: the socket write moved OFF the caller. `Bearer.send` is invoked from the driver's
        // pump() on the single serial `hop.core` thread that owns all node state, so a blocking
        // L2CAP write there stalled every other link, all inbound processing, and tick(). This
        // thread owns the blocking write instead; sendData only enqueues.
        thread(name = "l2cap-tx") { while (proto.writePendingOnce()) { /* drain until closed */ } }
        sched.scheduleAtFixedRate({ proto.tick() }, PING_MS, PING_MS, TimeUnit.MILLISECONDS)
    }

    /// Bearer.send entry point: wrap the consumer's application bytes in a DATA frame (0x10) and send.
    override fun sendData(bytes: ByteArray) = proto.sendData(bytes)

    override fun close(why: String) = proto.close(why)
}

// ---- ACCEPTOR (peripheral): session-stable L2CAP listener + one GATT read char + advertiser.
//      SPEC §3.1 / §7.1. ----
@SuppressLint("MissingPermission")
internal class Peripheral(
    private val ctx: Context,
    private val myId: ByteArray,
    private val mintLinkId: () -> Long,
    private val onAdopt: (Link) -> Boolean,
    private val onLink: (Link) -> Unit,
    private val onData: (Link, ByteArray) -> Unit,
    private val onClose: (Link) -> Unit,
) {
    private val adapter =
        (ctx.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter
    private var server: BluetoothServerSocket? = null

    @Volatile
    private var psm = 0
    private var gattServer: BluetoothGattServer? = null
    private var advSet: AdvertisingSet? = null

    private var beaconSet: AdvertisingSet? = null
    private val beaconSched = Executors.newSingleThreadScheduledExecutor()

    @Volatile
    private var stopped = false
    private val beaconCb = object : AdvertisingSetCallback() {
        override fun onAdvertisingSetStarted(set: AdvertisingSet?, txPower: Int, status: Int) {
            beaconSet = set; Log.i(TAG, "BEACON started status=$status txPower=$txPower")
        }
        override fun onAdvertisingSetStopped(set: AdvertisingSet?) {
            beaconSet = null; Log.i(TAG, "BEACON stopped")
        }
    }

    fun start() {
        stopped = false
        openServer()
        startGattServer() // R10: advertise only from onServiceAdded
        startBeacon()
        startBeaconCycler()
        startSelfHeal()   // F-12: re-arm listener/advertiser/beacon if any of them drops
        startAdvertiserProbe() // android-07: actively recycle a silently-wedged advertiser
    }

    // F-10: opening the L2CAP listener can throw (BT off at launch, transient adapter error). Guard it
    // so it never propagates out of start() and aborts the other bearers; the self-heal loop / BT-on
    // event re-opens. Runs the accept loop; if the socket dies while we're still up, drop it so
    // self-heal re-opens instead of the loop breaking permanently.
    private fun openServer() {
        if (stopped || server != null) return
        val s = try {
            adapter.listenUsingInsecureL2capChannel() // INSECURE LE CoC, no bonding
        } catch (e: Exception) {
            Log.w(TAG, "PERIPHERAL listen failed (${e.message}) - self-heal will retry")
            return
        }
        server = s
        psm = s.psm
        Log.i(TAG, "PERIPHERAL listening psm=$psm myId=${myId.toHex().take(8)}")
        thread(name = "l2cap-accept") {
            while (!stopped) {
                val sock = try {
                    s.accept()
                } catch (e: IOException) {
                    Log.i(TAG, "ACCEPT loop ended: ${e.message}")
                    break
                }
                Log.i(TAG, "ACCEPTED inbound L2CAP - wrapping link (reaper armed)")
                val link = Link(sock, mintLinkId(), isDialer = false, myId, onLink, onData, onClose)
                // PLAT-001: hand the link to the bearer BEFORE starting it, so a stop() that lands now
                // can close it. `accept()` returns a socket we are already holding, so the `!stopped`
                // loop condition above cannot cover this window: the bearer decides.
                if (!onAdopt(link)) {
                    Log.i(TAG, "ACCEPTED but bearer is stopped - dropping inbound L2CAP")
                    link.close("bearer-stopped")
                    continue
                }
                link.start()
            }
            if (!stopped && server === s) { server = null } // let self-heal re-open a dead listener
        }
    }

    // F-12: periodic self-heal (SPEC §7.1). Nothing else re-arms a wedged/stopped advertiser or a
    // dead listener once running; onServiceAdded only fires once. While BT is on, re-open the server
    // if it died and (idempotently) re-arm the advertiser + beacon.
    private fun startSelfHeal() {
        beaconSched.scheduleAtFixedRate({
            if (stopped) return@scheduleAtFixedRate
            try {
                if (adapter.isEnabled) {
                    if (server == null) openServer()
                    startAdvertise()
                    startBeacon()
                }
            } catch (_: Exception) {}
        }, HEAL_INTERVAL_S, HEAL_INTERVAL_S, TimeUnit.SECONDS)
    }

    fun stop() {
        stopped = true
        beaconSched.shutdownNow() // F-12: also stops the beacon cycler + self-heal (was leaking)
        try { gattServer?.close() } catch (_: Exception) {}
        gattServer = null
        try { server?.close() } catch (_: Exception) {}
        server = null
        try { advSet?.let { adapter.bluetoothLeAdvertiser?.stopAdvertisingSet(advCb) } } catch (_: Exception) {}
        advSet = null
        try { beaconSet?.let { adapter.bluetoothLeAdvertiser?.stopAdvertisingSet(beaconCb) } } catch (_: Exception) {}
        beaconSet = null
    }

    private fun startGattServer() {
        val mgr = ctx.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
        gattServer = mgr.openGattServer(ctx, object : BluetoothGattServerCallback() {
            override fun onServiceAdded(status: Int, service: BluetoothGattService) { // R10
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    Log.i(TAG, "GATT service added - starting advertiser")
                    startAdvertise()
                } else {
                    Log.w(TAG, "GATT addService failed status=$status")
                }
            }

            override fun onCharacteristicReadRequest(
                d: BluetoothDevice,
                reqId: Int,
                off: Int,
                ch: BluetoothGattCharacteristic,
            ) {
                val v = byteArrayOf((psm ushr 8).toByte(), psm.toByte()) + myId // [2B PSM][16B id]
                Log.d(TAG, "GATT read -> returning psm=$psm to ${d.address}")
                gattServer?.sendResponse(d, reqId, BluetoothGatt.GATT_SUCCESS, 0, v)
            }
        })
        val svc = BluetoothGattService(SERVICE_UUID.uuid, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        svc.addCharacteristic(
            BluetoothGattCharacteristic(
                ENDPOINT_CHAR,
                BluetoothGattCharacteristic.PROPERTY_READ,
                BluetoothGattCharacteristic.PERMISSION_READ,
            ),
        )
        gattServer?.addService(svc) // async → onServiceAdded
    }

    private val advCb = object : AdvertisingSetCallback() {
        override fun onAdvertisingSetStarted(set: AdvertisingSet?, txPower: Int, status: Int) {
            advSet = set
            Log.i(TAG, "ADVERTISING started status=$status txPower=$txPower prefix=${myId.copyOfRange(0, 6).toHex()}")
        }

        override fun onAdvertisingSetStopped(set: AdvertisingSet?) {
            advSet = null
            Log.i(TAG, "ADVERTISING stopped")
        }
    }

    // §7.1: idempotent self-heal - no-op while live, recovers a wedged advertiser.
    fun startAdvertise() {
        if (advSet != null) return
        val adv = adapter.bluetoothLeAdvertiser ?: return
        val params = AdvertisingSetParameters.Builder()
            .setLegacyMode(true).setConnectable(true).setScannable(true)
            .setInterval(AdvertisingSetParameters.INTERVAL_MEDIUM)
            .setTxPowerLevel(AdvertisingSetParameters.TX_POWER_MEDIUM).build()
        val data = AdvertiseData.Builder()
            .addServiceUuid(SERVICE_UUID)
            .addManufacturerData(MFG_ID, myId.copyOfRange(0, 6)) // 6-byte prefix
            .build()
        adv.startAdvertisingSet(params, data, null, null, null, advCb)
    }

    fun startBeacon() {
        if (beaconSet != null) return
        val adv = adapter.bluetoothLeAdvertiser ?: return
        if (!adapter.isMultipleAdvertisementSupported) {     // controller can't run 2 sets at once
            Log.w(TAG, "multi-advertisement UNSUPPORTED - iBeacon skipped (time-slice fallback not implemented)")
            return
        }
        val params = AdvertisingSetParameters.Builder()
            .setLegacyMode(true)        // REQUIRED: iOS CoreLocation only detects legacy-PDU iBeacons
            .setConnectable(false).setScannable(false)
            .setInterval(AdvertisingSetParameters.INTERVAL_MEDIUM)
            .setTxPowerLevel(AdvertisingSetParameters.TX_POWER_MEDIUM).build()
        val data = AdvertiseData.Builder()
            .setIncludeDeviceName(false).setIncludeTxPowerLevel(false)
            .addManufacturerData(APPLE_COMPANY_ID, iBeaconPayload(BEACON_UUID, 1, 1, -59)).build()
        adv.startAdvertisingSet(params, data, null, null, null, beaconCb)
    }

    // android-07: force-recycle the connectable advertiser on a coarse timer. onAdvertisingSetStopped
    // nulls advSet, so the delayed startAdvertise() re-arms it; a wedged set that never emits the stop
    // callback is torn down here regardless. Guarded on adapter.isEnabled + not stopped so it never
    // fights the BT-off teardown.
    fun startAdvertiserProbe() {
        beaconSched.scheduleAtFixedRate({
            if (stopped) return@scheduleAtFixedRate
            try {
                if (!adapter.isEnabled) return@scheduleAtFixedRate
                Log.i(TAG, "ADV PROBE: force stop+restart advertiser (wedge recovery)")
                adapter.bluetoothLeAdvertiser?.stopAdvertisingSet(advCb); advSet = null
                beaconSched.schedule({ if (!stopped) startAdvertise() }, ADV_PROBE_GAP_MS, TimeUnit.MILLISECONDS)
            } catch (_: Exception) {}
        }, ADV_PROBE_MS, ADV_PROBE_MS, TimeUnit.MILLISECONDS)
    }

    // Manufacture iOS region exit→enter so a force-quit iOS app that is sitting adjacent gets relaunched.
    fun startBeaconCycler() {
        beaconSched.scheduleAtFixedRate({
            try {
                Log.i(TAG, "BEACON cycle: stop (force iOS region exit)")
                adapter.bluetoothLeAdvertiser?.stopAdvertisingSet(beaconCb); beaconSet = null
                beaconSched.schedule({ startBeacon() }, BEACON_EXIT_GAP_MS, TimeUnit.MILLISECONDS)
            } catch (_: Exception) {}
        }, BEACON_CYCLE_MS, BEACON_CYCLE_MS, TimeUnit.MILLISECONDS)
    }
}

// ---- DIALER (central): one persistent scan → connectGatt → read PSM+id →
//      createInsecureL2capChannel → connect. SPEC §3.2 / §7.2 / §7.3. ----
@SuppressLint("MissingPermission")
internal class Central(
    private val ctx: Context,
    private val myId: ByteArray,
    private val mintLinkId: () -> Long,
    private val onAdopt: (Link) -> Boolean,
    /// PLAT-001: has the BEARER been stopped? Distinct from this plane's own `stopped`, which is only set
    /// once teardown reaches it. Used to tell "the peer failed us" from "we tore this down ourselves", so
    /// a local stop never charges dial backoff against an innocent peer.
    private val bearerStopped: () -> Boolean,
    private val onLink: (Link) -> Unit,
    private val onData: (Link, ByteArray) -> Unit,
    private val onClose: (Link) -> Unit,
    private val haveLinkTo: (ByteArray) -> Boolean,
    private val haveLinkToPrefix: (ByteArray) -> Boolean,
) {
    private val adapter =
        (ctx.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter
    private val main = Handler(Looper.getMainLooper())
    // android-04: every dial-state map below is read/mutated from THREE contexts - the main handler
    // (tryDial / scan callbacks), the Binder GATT-callback threads (gattCb / handleRead), and the
    // l2cap-dial thread. HashMap under concurrent mutation corrupts (a MAC stuck in inFlight silently
    // wedges all future dials to that device), so ONE lock now guards every access. Hold `dial` only
    // for map bookkeeping; never call Android/GATT under it.
    private val dial = Any()
    // The per-target dial bookkeeping (inFlight slots, R2/R7 backoff, prefix promotion, R4 waits) is the
    // pure, unit-tested DialState; `dial` provides its mutual exclusion (held across every call below).
    private val dialState = DialState()
    private val gattByAddr = HashMap<String, BluetoothGatt>()
    private class Visit(
        val gatt: BluetoothGatt,
        var characteristics: List<BluetoothGattCharacteristic> = emptyList(),
        var expected: BluetoothGattCharacteristic? = null,
        var opening: ByteArray? = null,
        var socket: BluetoothSocket? = null,
        val read: MutableList<String> = mutableListOf(),
        val opened: MutableList<String> = mutableListOf(),
        val skipped: MutableList<String> = mutableListOf(),
    )
    private val visits = HashMap<String, Visit>()
    private val linksByGatt = HashMap<BluetoothGatt, MutableSet<Link>>()
    // android-05: the per-dial 12s timeout Runnable, keyed by MAC, so a completing dial can cancel it
    // before it fires against a newer GATT for the same address.
    private val dialTimeouts = HashMap<String, Runnable>()
    private val scanStarts = ArrayDeque<Long>() // R9: 30 s sliding window of startScan times
    private var scanning = false
    private var currentMode = -1

    /// Set by [stop], cleared by [start]. BLE scan results arrive on a HANDLER, so a callback can
    /// already be queued when stop() runs: it would then find a freshly-cleared dial slot and connect,
    /// bringing a link back up on a bearer that is supposed to be down. Observed on a Pixel 7 the
    /// moment per-transport disable landed: teardown closed 3 links, then a DIALING 10ms later
    /// re-established one. `scanning` cannot serve as this guard because it tracks whether the SCANNER
    /// is armed, not whether the bearer is meant to be running.
    @Volatile
    private var stopped = false

    fun start() {
        stopped = false
        applyScan(ScanSettings.SCAN_MODE_LOW_LATENCY)
    }

    fun stop() {
        stopped = true
        try { if (scanning) adapter.bluetoothLeScanner?.stopScan(scanCb) } catch (_: Exception) {}
        scanning = false
        currentMode = -1
        val gatts: List<BluetoothGatt>
        val sockets: List<BluetoothSocket>
        val timeouts: List<Runnable>
        synchronized(dial) {
            gatts = gattByAddr.values.toList()
            gattByAddr.clear()
            sockets = visits.values.mapNotNull { it.socket }
            visits.clear()
            linksByGatt.clear()
            timeouts = dialTimeouts.values.toList()
            dialTimeouts.clear()
            dialState.clearInFlight()
        }
        gatts.forEach { try { it.close() } catch (_: Exception) {} }
        sockets.forEach { try { it.close() } catch (_: Exception) {} }
        timeouts.forEach { main.removeCallbacks(it) }
    }

    fun requestScanMode(mode: Int, debounceMs: Long) { // R9: hysteresis (Node passes 10 s down / 2 s up)
        main.postDelayed({ if (mode != currentMode) applyScan(mode) }, debounceMs)
    }

    private fun applyScan(mode: Int) { // R9: never the 5th startScan in any 30 s window
        // The throttle guard below and requestScanMode both re-enter through main.postDelayed, so a
        // deferred call can land after stop() and re-arm the scanner on a bearer meant to be down.
        if (stopped) return
        val now = System.currentTimeMillis()
        while (scanStarts.isNotEmpty() && now - scanStarts.first() > 30_000) scanStarts.removeFirst()
        if (scanStarts.size >= 4) {
            val wait = 30_000 - (now - scanStarts.first()) + 100
            Log.w(TAG, "SCAN start deferred ${wait}ms (throttle guard)")
            main.postDelayed({ applyScan(mode) }, wait)
            return
        }
        val sc = adapter.bluetoothLeScanner ?: return
        if (scanning) sc.stopScan(scanCb)
        val filters = listOf(ScanFilter.Builder().setServiceUuid(SERVICE_UUID).build())
        sc.startScan(filters, ScanSettings.Builder().setScanMode(mode).build(), scanCb)
        scanning = true
        currentMode = mode
        scanStarts.addLast(now)
        Log.i(TAG, "SCAN started mode=$mode (0=LOW_POWER 1=BALANCED 2=LOW_LATENCY)")
    }

    private val scanCb = object : ScanCallback() {
        override fun onScanResult(type: Int, r: ScanResult) {
            val pre = r.scanRecord?.getManufacturerSpecificData(MFG_ID)
                ?.let { if (it.size >= 6) it.copyOfRange(0, 6) else null }
            val dev = r.device
            val dialNow = if (pre != null) nodeIdGreater(myId.copyOfRange(0, 6), pre) else true // §2.1
            if (dialNow) {
                tryDial(dev, pre)
            } else if (synchronized(dial) { dialState.addWait(dev.address) }) { // R4: one wait per peer
                main.postDelayed({
                    synchronized(dial) { dialState.removeWait(dev.address) }
                    if (pre != null && haveLinkToPrefix(pre)) return@postDelayed // R4: gate on link map
                    Log.d(TAG, "WAIT-TIMEOUT fired -> dialing ${dev.address}")
                    tryDial(dev, pre)
                }, 4000L + (0..1000L).random())
            }
        }

        override fun onScanFailed(errorCode: Int) {
            Log.w(TAG, "SCAN failed errorCode=$errorCode")
        }
    }

    private fun tryDial(dev: BluetoothDevice, pre: ByteArray?) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { tryDial(dev, pre) }
            return
        }
        if (stopped || (pre != null && haveLinkToPrefix(pre))) return
        val addr = dev.address
        val key = pre?.toHex() ?: addr
        val existing = synchronized(dial) {
            if (!dialState.tryClaim(addr, key, System.currentTimeMillis(), haveLinkTo)) return
            gattByAddr[addr]?.let { g -> Visit(g).also { visits[addr] = it } }
        }
        if (existing != null) {
            restartTimeout(existing)
            refreshGattCache(existing.gatt)
            if (!existing.gatt.discoverServices()) finishVisit(existing.gatt, true, existing)
            return
        }
        val g = try {
            dev.connectGatt(ctx, false, gattCb, BluetoothDevice.TRANSPORT_LE, BluetoothDevice.PHY_LE_1M_MASK, main)
        } catch (e: Exception) {
            synchronized(dial) { dialState.fail(addr, System.currentTimeMillis(), (0..1000L).random()) }
            pumpServiceChanges()
            return
        }
        val visit = synchronized(dial) {
            if (stopped) {
                dialState.release(addr)
                null
            } else {
                gattByAddr[addr] = g
                Visit(g).also { visits[addr] = it }
            }
        }
        if (visit == null) { g.close(); pumpServiceChanges(); return }
        restartTimeout(visit)
    }

    private fun restartTimeout(visit: Visit) {
        val g = visit.gatt
        val addr = g.device.address
        val timeout = object : Runnable {
            override fun run() {
                finishVisit(g, true, visit, timeout = this)
            }
        }
        val old = synchronized(dial) {
            if (visits[addr] !== visit) return
            dialTimeouts.put(addr, timeout)
        }
        old?.let { main.removeCallbacks(it) }
        main.postDelayed(timeout, DIAL_TIMEOUT_MS)
    }

    private fun refreshGattCache(g: BluetoothGatt) {
        runCatching { g.javaClass.getMethod("refresh").invoke(g) }
            .onFailure { Log.w(TAG, "GATT cache refresh unavailable: ${it.javaClass.simpleName}") }
    }

    private val gattCb = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            val addr = g.device.address
            if (synchronized(dial) { gattByAddr[addr] !== g }) return
            if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH)
                if (synchronized(dial) { dialState.hasVisited(addr) }) refreshGattCache(g)
                if (!g.discoverServices()) finishVisit(g, true)
            } else {
                finishVisit(g, true, disconnected = true)
            }
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            val addr = g.device.address
            val chars = if (status == BluetoothGatt.GATT_SUCCESS) {
                g.services.filter { it.uuid == SERVICE_UUID.uuid }
                    .mapNotNull { it.getCharacteristic(ENDPOINT_CHAR) }.take(8)
            } else emptyList()
            val visit = synchronized(dial) {
                val current = visits[addr]?.takeIf { it.gatt === g } ?: return
                current.characteristics = chars
                dialState.instances(addr, chars.size)
                current
            }
            restartTimeout(visit)
            readNext(visit)
        }

        override fun onServiceChanged(g: BluetoothGatt) {
            val addr = g.device.address
            synchronized(dial) {
                if (gattByAddr[addr] !== g) return
                dialState.queueServiceChange(addr)
            }
            pumpServiceChanges()
        }

        override fun onCharacteristicRead(
            g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray, status: Int,
        ) = handleRead(g, ch, value, status)

        @Deprecated("Deprecated in API 33")
        override fun onCharacteristicRead(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            @Suppress("DEPRECATION")
            handleRead(g, ch, ch.value ?: ByteArray(0), status)
        }
    }

    private fun readNext(visit: Visit) {
        val g = visit.gatt
        val addr = g.device.address
        val ch = synchronized(dial) {
            if (visits[addr] !== visit) return
            val index = dialState.nextInstance(addr)
            if (index == null) null else visit.characteristics[index].also { visit.expected = it }
        }
        if (ch == null) { finishVisit(g, false, visit); return }
        restartTimeout(visit)
        if (!g.readCharacteristic(ch)) handleRead(g, ch, ByteArray(0), BluetoothGatt.GATT_FAILURE)
    }

    private fun handleRead(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray, status: Int) {
        val addr = g.device.address
        val visit = synchronized(dial) {
            val v = visits[addr]?.takeIf { it.gatt === g } ?: return
            val expected = v.expected ?: return
            if (expected !== ch || expected.instanceId != ch.instanceId ||
                expected.service.instanceId != ch.service.instanceId) return
            v.expected = null
            v
        }
        restartTimeout(visit)
        val psm = if (value.size >= 2) ((value[0].toInt() and 255) shl 8) or (value[1].toInt() and 255) else 0
        if (status != BluetoothGatt.GATT_SUCCESS || value.size < 18 || psm == 0) {
            synchronized(dial) { visit.skipped += "read" }
            readNext(visit)
            return
        }
        val peer = value.copyOfRange(2, 18)
        val label = peer.toHex().take(12)
        val open = synchronized(dial) {
            if (visits[addr] !== visit) return
            visit.read += label
            dialState.readPeer(addr, peer, System.currentTimeMillis(), haveLinkTo).also {
                if (it) visit.opening = peer else visit.skipped += label
            }
        }
        if (!open) { readNext(visit); return }
        restartTimeout(visit)
        thread(name = "l2cap-dial") {
            var socket: BluetoothSocket? = null
            try {
                val sock = g.device.createInsecureL2capChannel(psm)
                socket = sock
                val accepted = synchronized(dial) {
                    if (visits[addr] !== visit || visit.opening !== peer) false
                    else { visit.socket = sock; true }
                }
                if (!accepted) { sock.close(); return@thread }
                sock.connect()
                val link = Link(
                    sock, mintLinkId(), isDialer = true, myId,
                    onUp = { l -> onLink(l); dialerLinkUp(peer) },
                    onData,
                    onClose = { l -> dialerLinkClosed(g, addr, peer, l); onClose(l) },
                )
                val active = synchronized(dial) {
                    if (visits[addr] !== visit || visit.opening !== peer) false
                    else {
                        visit.socket = null
                        visit.opening = null
                        visit.opened += label
                        linksByGatt.getOrPut(g) { mutableSetOf() }.add(link)
                        true
                    }
                }
                if (!active) { sock.close(); return@thread }
                if (!onAdopt(link)) link.close("bearer-stopped") else link.start()
                restartTimeout(visit)
                readNext(visit)
            } catch (e: IOException) {
                socket?.let { runCatching { it.close() } }
                val active = synchronized(dial) {
                    if (visits[addr] !== visit || visit.opening !== peer) false
                    else {
                        visit.socket = null
                        visit.opening = null
                        visit.skipped += label
                        if (!stopped && !bearerStopped()) dialState.peerFailed(peer, System.currentTimeMillis(), (0..1000L).random())
                        else dialState.peerCancelled(peer)
                        true
                    }
                }
                if (active) { restartTimeout(visit); readNext(visit) }
            }
        }
    }

    private fun pumpServiceChanges() {
        main.post {
            while (!stopped) {
                val visit = synchronized(dial) {
                    val addr = dialState.pendingServiceChanges().firstOrNull {
                        gattByAddr.containsKey(it) && !visits.containsKey(it)
                    } ?: return@post
                    if (!dialState.claimServiceChange(addr)) return@post
                    dialState.clearServiceChange(addr)
                    Visit(gattByAddr.getValue(addr)).also { visits[addr] = it }
                }
                restartTimeout(visit)
                refreshGattCache(visit.gatt)
                if (!visit.gatt.discoverServices()) finishVisit(visit.gatt, true, visit)
            }
        }
    }

    private fun finishVisit(
        g: BluetoothGatt,
        aborted: Boolean,
        expected: Visit? = null,
        disconnected: Boolean = false,
        timeout: Runnable? = null,
    ) {
        val addr = g.device.address
        val result = synchronized(dial) {
            if (gattByAddr[addr] !== g || (timeout != null && dialTimeouts[addr] !== timeout)) return
            val v = visits[addr]
            if (expected != null && v !== expected) return
            if (v == null && !disconnected) return
            if (v != null) {
                visits.remove(addr)
                v.opening?.let {
                    if (!stopped && !bearerStopped()) dialState.peerFailed(it, System.currentTimeMillis(), (0..1000L).random())
                    else dialState.peerCancelled(it)
                }
                if (!stopped && !bearerStopped()) dialState.endVisit(addr, System.currentTimeMillis(), aborted, (0..1000L).random())
                else dialState.release(addr)
            }
            if (disconnected) dialState.clearServiceChange(addr)
            val close = disconnected || (linksByGatt[g].isNullOrEmpty() && !dialState.hasServiceChange(addr))
            if (close) gattByAddr.remove(addr)
            Triple(v, close, dialTimeouts.remove(addr))
        }
        result.third?.let { main.removeCallbacks(it) }
        result.first?.let { v ->
            v.socket?.let { runCatching { it.close() } }
            Log.d(TAG, "VISIT dev=$addr instances=${v.characteristics.size} read=${v.read} opened=${v.opened} skipped=${v.skipped} aborted=$aborted")
        }
        if (result.second) g.close()
        pumpServiceChanges()
    }

    private fun dialerLinkUp(peer: ByteArray) {
        synchronized(dial) { dialState.succeededForAddr(peer) }
    }

    private fun dialerLinkClosed(g: BluetoothGatt, addr: String, peer: ByteArray, l: Link) {
        val close = synchronized(dial) {
            linksByGatt[g]?.let { links ->
                links.remove(l)
                if (links.isEmpty()) linksByGatt.remove(g)
            }
            if (!l.up && !stopped && !bearerStopped()) dialState.peerFailed(peer, System.currentTimeMillis(), (0..1000L).random())
            else if (!l.up) dialState.peerCancelled(peer)
            val unused = visits[addr]?.gatt !== g && linksByGatt[g].isNullOrEmpty() && !dialState.hasServiceChange(addr)
            if (unused && gattByAddr[addr] === g) gattByAddr.remove(addr)
            unused
        }
        if (close) g.close()
        pumpServiceChanges()
    }
}

// ---- BleBearer: owns myId, both planes, the dedup map (§2.3) + the linkId map, scan-mode downshift
//      (R9), STATUS timer, power-off teardown (R11). Runs the symmetric dual role. SPEC §9. ----
//
// The Android mirror of apple/HopBearers' BleBearer. THREADING: link callbacks (onUp/onData/onClose),
// the haveLinkTo* probes, send routing, and STATUS all run on MULTIPLE threads (per-link l2cap-rx/dial
// threads, the main Handler, the accept thread). Every map mutation/read is guarded by `lock`.
class BleBearer(private val ctx: Context, private val myId: ByteArray) : Bearer {
    /// Where links surface. Set by the consumer (or a BearerManager) before `start()`.
    override var sink: LinkSink? = null
    /// Short transport tag for the consumer's UI (Bearer contract). BLE links surface as "BT".
    override val transportName = "BT"

    private val lock = Any()
    private val linksByPeerId = HashMap<String, BleLink>()   // dedup: one survivor per peer (SPEC §2.3)
    private val linksByLinkId = HashMap<Long, BleLink>()     // send routing + linkUp/linkDown pairing
    // PLAT-001: EVERY constructed link, from the moment its socket is up until it closes, including the
    // ones that have not completed HELLO. The two maps above are populated in onUp, so before this
    // existed a link that was mid-handshake when stop() ran was in neither of them: closeAll() could
    // not reach it, its rx/tx threads and 1 Hz keepalive kept running, and it then surfaced a link on a
    // transport the user had switched off. The LAN bearer has kept this map (`allLinksByLinkId`,
    // "includes pre-HELLO and active links") since it was written; the BLE pair had nothing.
    private val allLinks = HashMap<Long, BleLink>()
    private var nextLinkId = 1L                            // monotonic LinkId, minted per established Link
    // PLAT-001: set by stop(), cleared by start(). Central already carried a `stopped` flag for the
    // scan-callback race (see its comment about the Pixel 7 regression), but it only gated tryDial, so
    // an already-accepted socket or an in-flight blocking dial walked straight past it. This one is the
    // BEARER's, and it gates the point where a link is handed over, whichever path produced it.
    @Volatile
    private var stopped = false

    private var central: Central? = null
    private var peripheral: Peripheral? = null
    private var statusExec: ScheduledExecutorService? = null
    private var btReceiver: BroadcastReceiver? = null   // F-10: watch BluetoothAdapter on/off

    // DIAG toggles via `adb shell setprop`:
    //   debug.blelab.noscan 1  → peripheral-only (don't scan/dial) - isolates scan-vs-peripheral starvation
    private val noScan = sysProp("debug.blelab.noscan") == "1"

    override fun start() {
        markStarted()
        Log.i(TAG, "NODE START myId=${myId.toHex()} - ${if (noScan) "PERIPHERAL-ONLY (noscan)" else "symmetric dual role (peripheral + central)"}")
        // F-10: recover from a Bluetooth adapter toggle (airplane mode, battery saver, the user, or a
        // stack reset). The shared BleBearer previously had ZERO adapter-state handling, so a toggle
        // left the device permanently deaf on BLE until the app was force-stopped. Watch STATE_OFF/ON
        // and tear down / bring the radios back up.
        val recv = object : BroadcastReceiver() {
            override fun onReceive(c: Context?, intent: Intent?) {
                when (intent?.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR)) {
                    BluetoothAdapter.STATE_ON -> {
                        Log.i(TAG, "BT STATE_ON - bringing radios up")
                        bringUpRadios()
                    }
                    BluetoothAdapter.STATE_OFF, BluetoothAdapter.STATE_TURNING_OFF -> {
                        Log.i(TAG, "BT STATE_OFF - tearing radios down")
                        tearDownRadios()
                    }
                }
            }
        }
        ctx.registerReceiver(recv, IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED))
        btReceiver = recv

        bringUpRadios()

        val ex = Executors.newSingleThreadScheduledExecutor()
        ex.scheduleAtFixedRate(
            { synchronized(lock) { Log.i(TAG, "STATUS links=${linksByPeerId.size}") } },
            5, 5, TimeUnit.SECONDS,
        )
        statusExec = ex
    }

    /// Create + start the peripheral and central. Idempotent-ish: a no-op if already up. Each start
    /// is isolated so one radio failing (e.g. BT momentarily unavailable) can't abort the other (F-10).
    private fun bringUpRadios() {
        synchronized(lock) {
            if (peripheral != null || central != null) return
            peripheral = Peripheral(
                ctx, myId,
                mintLinkId = { mint() },
                onAdopt = { adopt(it) },
                onLink = { onUp(it) },
                onData = { l, b -> onData(l, b) },
                onClose = { onClose(it) },
            )
            central = Central(
                ctx, myId,
                mintLinkId = { mint() },
                onAdopt = { adopt(it) },
                bearerStopped = { isStopped() },
                onLink = { onUp(it) },
                onData = { l, b -> onData(l, b) },
                onClose = { onClose(it) },
                haveLinkTo = { synchronized(lock) { linksByPeerId.containsKey(it.toHex()) } },
                haveLinkToPrefix = { pre ->
                    synchronized(lock) {
                        val h = pre.toHex(); linksByPeerId.keys.any { it.startsWith(h) }
                    }
                },
            )
        }
        try { peripheral?.start() } catch (e: Exception) { Log.w(TAG, "peripheral start failed: ${e.message}") }
        if (!noScan) {
            try { central?.start() } catch (e: Exception) { Log.w(TAG, "central start failed: ${e.message}") }
        } else {
            Log.i(TAG, "central scan/dial SUPPRESSED (debug.blelab.noscan=1)")
        }
    }

    private fun tearDownRadios() {
        closeAll()
        val (c, p) = synchronized(lock) {
            val c = central; val p = peripheral
            central = null; peripheral = null
            c to p
        }
        try { c?.stop() } catch (_: Exception) {}
        try { p?.stop() } catch (_: Exception) {}
    }

    override fun stop() { // SPEC R11: STATE_OFF / teardown
        // Set FIRST: from here on no link may be adopted or surfaced, whichever radio thread produced
        // it. That is what BearerManager.setEnabled(tag, false) promises the caller.
        stopped = true
        btReceiver?.let { try { ctx.unregisterReceiver(it) } catch (_: Exception) {} }
        btReceiver = null
        statusExec?.shutdownNow(); statusExec = null
        tearDownRadios()
    }

    override fun send(bytes: ByteArray, link: LinkId) {
        val l = synchronized(lock) { linksByLinkId[link] } // no-op if link closed/unknown
        l?.sendData(bytes)
    }

    private fun mint(): Long = synchronized(lock) { val id = nextLinkId; nextLinkId += 1; id }

    /// PLAT-001: called by the radio planes the instant a link's socket is up, BEFORE HELLO. Returns
    /// false if the bearer is stopped, in which case the caller closes the link instead of starting it.
    /// Registering here is what lets [closeAll] reach a link that never completes its handshake.
    internal var maxPreauthLinks = 16
    internal var maxLinks = 32

    internal fun adopt(link: BleLink): Boolean {
        synchronized(lock) {
            if (stopped) return false
            val preauth = allLinks.values.count { !it.isSecured }
            if (preauth >= maxPreauthLinks || allLinks.size >= maxLinks) return false
            allLinks[link.linkId] = link
        }
        return true
    }

    override fun close(link: Long) {
        val l = synchronized(lock) { allLinks[link] }
        l?.close("preauth-deadline")
    }

    override fun authenticated(link: Long) {
        synchronized(lock) {
            allLinks[link]?.markSecured()
        }
    }

    internal fun isStopped(): Boolean = stopped

    /// start(): the bearer is meant to be running again, so [adopt] accepts links once more.
    internal fun markStarted() { stopped = false }

    internal fun onUp(link: BleLink) { // HELLO completed: surface to sink, then dedup (§2.3)
        val peer = link.peerId ?: return
        // PLAT-001: HELLO can complete after the bearer was stopped (the user switched the transport
        // off while this channel was mid-handshake). Surfacing it would hand the consumer a link on a
        // transport that is supposed to be down, so close it instead. It was never in linksByLinkId,
        // so this close emits no linkDown.
        if (stopped) { link.close("bearer-stopped"); return }
        val key = peer.toHex()
        synchronized(lock) {
            linksByLinkId[link.linkId] = link // register for send routing + down pairing
            allLinks[link.linkId] = link      // PLAT-001: idempotent; adopt() normally got here first
        }
        // Surface this leg BEFORE dedup: both legs of a duplicate pair get a linkUp, then dedup closes the
        // loser → the consumer sees that loser's linkDown. NOTE this DIFFERS from the Apple BLE bearer,
        // which under apple-12 dedups BEFORE surfacing (its loser never reaches sink.linkUp). Left as-is
        // here so the consumer-visible link events don't change; unifying on the Apple ordering (to avoid
        // the doomed-handshake churn apple-12 fixed) is a deliberate follow-up, not a silent change here.
        sink?.linkUp(link.linkId, if (link.isDialer) HopRole.DIALER else HopRole.ACCEPTOR, peer)
        var drop: BleLink? = null
        synchronized(lock) {
            val existing = linksByPeerId[key]
            if (existing == null || existing === link) {
                linksByPeerId[key] = link
            } else {
                // android-r2-07: the greater-nodeId keep-rule, now via the unit-tested pure BleDedup so
                // this historically defect-prone seam has coverage. keepDialed = am-I-greater; keep the
                // channel whose isDialer matches, so both ends independently pick the same survivor.
                val amGreater = nodeIdGreater(myId, peer)
                val keep = when (BleDedup.decide(amGreater, existing.isDialer, link.isDialer)) {
                    BleDedupKeep.EXISTING -> existing
                    BleDedupKeep.INCOMING -> link
                }
                val loser = if (keep === link) existing else link
                drop = loser
                linksByPeerId[key] = keep // R3: set survivor BEFORE closing the dropped channel
                Log.i(TAG, "LINKFLOW DEDUP keep=${keep.linkId} drop=${loser.linkId} isDialer=${keep.isDialer} peer=${key.take(8)}")
            }
        }
        drop?.close("dedup") // outside lock: close → onClose → sink.linkDown for the loser
        updateScan()
    }

    internal fun onData(link: BleLink, bytes: ByteArray) {
        sink?.linkBytes(link.linkId, bytes) // one DATA frame → consumer
    }

    internal fun onClose(link: BleLink) { // R3: identity-checked removal
        val peer = link.peerId
        var removedPeer = false
        val wasUp: Boolean
        synchronized(lock) {
            if (allLinks[link.linkId] === link) allLinks.remove(link.linkId)   // PLAT-001
            wasUp = linksByLinkId.remove(link.linkId) != null // true iff linkUp had fired
            if (peer != null) {
                val key = peer.toHex()
                if (linksByPeerId[key] === link) { linksByPeerId.remove(key); removedPeer = true }
            }
        }
        if (wasUp) sink?.linkDown(link.linkId) // pair every linkDown with a prior linkUp
        if (removedPeer) updateScan()
    }

    fun closeAll() { // SPEC R11: drop all local links on power-off / stop
        // PLAT-001: iterate `allLinks`, not `linksByPeerId`. The peer map holds only links that
        // completed HELLO, so closing it alone left every mid-handshake socket running with its own
        // rx/tx threads and keepalive: exactly the link that then came up on a "disabled" transport.
        val all = synchronized(lock) { allLinks.values.toList() }
        all.forEach { it.close("power-off") }
    }

    /// PLAT-001 test seam: how many links the bearer is tracking, INCLUDING pre-HELLO ones.
    internal fun trackedLinkCount(): Int = synchronized(lock) { allLinks.size }

    private fun updateScan() {
        if (noScan) return
        val empty = synchronized(lock) { linksByPeerId.isEmpty() }
        if (empty) {
            central?.requestScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY, 2000)
        } else {
            central?.requestScanMode(ScanSettings.SCAN_MODE_BALANCED, 10_000) // R9: 10 s downshift hysteresis
        }
    }
}

internal fun sysProp(key: String): String = try {
    @Suppress("UNCHECKED_CAST")
    val m = Class.forName("android.os.SystemProperties").getMethod("get", String::class.java)
    (m.invoke(null, key) as? String) ?: ""
} catch (_: Throwable) { "" }
