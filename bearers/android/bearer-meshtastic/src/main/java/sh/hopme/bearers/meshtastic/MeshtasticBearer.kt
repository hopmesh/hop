package sh.hopme.bearers.meshtastic

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.ParcelUuid
import android.util.Log
import sh.hopme.Bearer
import sh.hopme.HopRole
import sh.hopme.LinkId
import sh.hopme.LinkSink
import sh.hopme.TAG
import sh.hopme.nodeIdGreater
import sh.hopme.toHex
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.security.SecureRandom
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit

// MeshtasticBearer - the Hop transport that RELAYS through a connected Meshtastic radio, the Android mirror
// of bearers/apple/HopBearerMeshtastic. A phone pairs with a nearby Meshtastic device over BLE; that device
// is a gateway into a LoRa mesh where every radio relays packets hop by hop. This bearer turns that mesh
// into a Hop transport: each remote Meshtastic node also running Hop becomes a peer, Hop link frames are
// fragmented into LoRa-sized Meshtastic packets on a private app port, and the mesh carries them. The
// consumer sees identical linkUp/linkBytes/linkDown semantics, keyed on the peer's 16-byte nodeId.
//
// TESTABILITY. All Meshtastic PROTOCOL logic (protobuf, fragmentation, the Hop link-frame grammar, dedup)
// lives in MeshtasticWire.kt and is unit-tested with no radio. This file owns the LINK STATE MACHINE and
// drives a `MeshtasticRadio` seam that moves raw ToRadio/FromRadio protobuf frames. In production the seam
// is AndroidMeshtasticRadio (the BluetoothGatt client, DEVICE-BOUND and excluded from the coverage
// denominator like :bearer-lan's NSD glue). In tests it is a fake radio, so the whole state machine runs on
// a plain JVM with an injected clock.
//
// THREADING. One single-thread executor (`work`) owns every link/reassembly/timer mutation, so the state
// machine is single-threaded end to end and needs no locks (mirrors the Apple bearer's serial queue). The
// radio delivers inbound frames onto this executor.

/** The seam between the state machine and the physical Meshtastic device. Moves opaque protobuf frames. */
internal interface MeshtasticRadio {
    var onConnect: ((Long) -> Unit)?
    var onDisconnect: ((Long) -> Unit)?
    var onFromRadio: ((Long, ByteArray) -> Unit)?
    fun start()
    fun stop()
    fun sendToRadio(bytes: ByteArray, generation: Long)
    fun setRadio(id: String?) {}
    fun scan(timeoutMs: Long): CompletableFuture<List<MeshtasticRadioInfo>> =
        CompletableFuture.completedFuture(emptyList())
}
data class MeshtasticRadioInfo(val id: String, val name: String?, val bonded: Boolean)
internal const val MESH_MAX_LINKS = 32


/** One logical link to a remote Meshtastic node (at most one per node num). */
internal class MeshLink(
    val linkId: Long,
    val nodeNum: Long,
    var peerId: ByteArray,
    val session: Int,
    /** True iff MY nodeId is the greater one (the Noise initiator). */
    val isGreater: Boolean,
    nowMs: Long,
) {
    var up = false
    var surfaced = false
    var authenticated = false
    var lastRxMs = nowMs
    var lastPingMs = nowMs
    var txSeq = 0L
    val role: HopRole get() = if (isGreater) HopRole.DIALER else HopRole.ACCEPTOR
    val peerShort: String get() = peerId.toHex().take(8)
}

internal class MeshIdSource(
    val message: Int = SecureRandom().nextInt(65536),
    val packet: Long = SecureRandom().nextInt().toLong() and 0xffffffffL,
    val session: () -> Int = { SecureRandom().nextInt(255) + 1 },
)

class MeshtasticBearer internal constructor(
    private val myId: ByteArray,
    private val radio: MeshtasticRadio,
    private val ids: MeshIdSource = MeshIdSource(),
) : Bearer {
    /**
     * Production constructor: talk to a real Meshtastic radio over BLE.
     *
     * `trustedAddress` pins the only radio this bearer may connect to. `requireBonded` (default true)
     * additionally refuses an unbonded peripheral. Without a selected address it does not connect.
     */
    constructor(
        context: Context,
        myId: ByteArray,
        trustedAddress: String? = null,
        requireBonded: Boolean = true,
    ) : this(
        myId,
        AndroidMeshtasticRadio(context).also {
            it.trustedAddress = trustedAddress
            it.requireBonded = requireBonded
        },
    )

    override var sink: LinkSink? = null
    /// Short transport tag for the consumer's UI (Bearer contract). Meshtastic/LoRa links surface as "LoRa".
    override val transportName = "LoRa"
    override val preauthDeadlineMs: Long = MESH_PREAUTH_MS.toLong()

    private var work = ScheduledThreadPoolExecutor(1)
    private val linksByNode = HashMap<Long, MeshLink>()
    private val linksByLinkId = HashMap<Long, MeshLink>()
    private val reassembler = MeshReassembler()
    private var nextLinkId = 1L
    private var nextMsgId = ids.message
    private var nextPktId = ids.packet
    private var sessionId = 1
    private var myNodeNum: Long? = null
    private var stopped = false
    private var lastBeaconMs = 0L
    private var configNonce = 1L
    private var radioGeneration: Long? = null

    override fun start() {
        val old = work.takeIf { it.isShutdown }
        if (old != null) {
            work = ScheduledThreadPoolExecutor(1)
            work.execute { old.awaitTermination(Long.MAX_VALUE, TimeUnit.NANOSECONDS) }
        }
        submit {
            stopped = false
            radio.onConnect = { generation -> submit { onRadioConnected(generation) } }
            radio.onDisconnect = { generation -> submit { onRadioDisconnected(generation) } }
            radio.onFromRadio = { generation, bytes ->
                submit { if (generation == radioGeneration) onFromRadio(bytes) }
            }
            radio.start()
        }
        try {
            work.scheduleAtFixedRate(
                { runCatching { runMaintenance(System.currentTimeMillis()) } },
                MESH_PING_MS, MESH_PING_MS, TimeUnit.MILLISECONDS,
            )
        } catch (_: RejectedExecutionException) {
            stopped = true
        }
        Log.i(TAG, "mesh node-start myId=${myId.toHex()} port=$MESH_HOP_PORTNUM")
    }

    override fun stop() {
        submit {
            stopped = true
            for (link in ArrayList(linksByNode.values)) teardown(link, "stop")
            radio.stop()
        }
        work.shutdown()
    }

    override fun send(bytes: ByteArray, link: LinkId) {
        submit {
            val l = linksByLinkId[link] ?: return@submit
            shipFrame(MeshFrame.data(bytes), l.nodeNum)
        }
    }

    fun scan(timeoutMs: Long): CompletableFuture<List<MeshtasticRadioInfo>> = radio.scan(timeoutMs)

    fun setRadio(id: String?) = radio.setRadio(id)

    override fun authenticated(link: Long) {
        submit {
            val peer = linksByLinkId[link] ?: return@submit
            if (!peer.authenticated) {
                peer.authenticated = true
                Log.i(TAG, "mesh link-authenticated peer=${peer.peerShort} node=${peer.nodeNum}")
            }
        }
    }

    override fun close(link: LinkId) {
        submit {
            val peer = linksByLinkId[link] ?: return@submit
            shipFrame(MeshFrame.hello(myId, peer.isGreater, MESH_HELLO_SESSION_DROP), peer.nodeNum)
            teardown(peer, "closed")
        }
    }

    // ---- Radio callbacks (all on the work thread) -----------------------------------------------------

    private fun onRadioConnected(generation: Long) {
        if (stopped) return
        radioGeneration = generation
        val next = ids.session()
        sessionId = if (next == sessionId) next % 255 + 1 else next
        Log.i(TAG, "mesh radio-connected, requesting config")
        configNonce += 1
        radio.sendToRadio(MeshtasticProto.encodeWantConfig(configNonce), generation)
        broadcastHello()
    }

    private fun onRadioDisconnected(generation: Long) {
        if (generation != radioGeneration) return
        radioGeneration = null
        for (link in ArrayList(linksByNode.values)) teardown(link, "radio down")
        myNodeNum = null
    }

    private fun onFromRadio(bytes: ByteArray) {
        if (stopped) return
        when (val inbound = MeshtasticProto.decodeFromRadio(bytes)) {
            is MeshInbound.MyNodeNum -> {
                if (myNodeNum != inbound.num) Log.i(TAG, "mesh my-node-num=${inbound.num}")
                myNodeNum = inbound.num
            }
            is MeshInbound.HopData -> {
                if (inbound.from == 0L || inbound.from == myNodeNum) return  // ignore our own echoes
                val body = reassembler.accept(inbound.from, inbound.payload, System.currentTimeMillis())
                    ?: return
                handleFrame(inbound.from, body)
            }
            is MeshInbound.ConfigComplete, is MeshInbound.QueueStatus -> {}
            null -> {}
        }
    }

    // ---- Hop link-frame handling ----------------------------------------------------------------------

    private fun handleFrame(node: Long, body: ByteArray) {
        if (body.isEmpty()) return
        linksByNode[node]?.let { it.lastRxMs = System.currentTimeMillis() }
        when (body[0].toInt() and 0xff) {
            M_HELLO -> if (body.size > MESH_HELLO_SESSION_OFFSET) MeshFrame.helloPeerId(body)?.let {
                onHello(node, it, body[MESH_HELLO_SESSION_OFFSET].toInt() and 0xff)
            }
            M_PING -> {
                val echo = body.copyOfRange(1, minOf(17, body.size))
                shipFrame(MeshFrame.pong(echo), node)
            }
            M_PONG -> { /* liveness only */ }
            M_DATA -> {
                val l = linksByNode[node] ?: return
                if (l.up) sink?.linkBytes(l.linkId, body.copyOfRange(1, body.size))
            }
            else -> { /* unknown */ }
        }
    }

    private fun onHello(node: Long, peerId: ByteArray, session: Int) {
        if (peerId.contentEquals(myId)) return
        val existing = linksByNode[node]
        if (session == MESH_HELLO_SESSION_DROP) {
            if (existing != null && existing.peerId.contentEquals(peerId)) teardown(existing, "peer closed")
            return
        }
        if (existing != null) {
            if (existing.session == session && existing.peerId.contentEquals(peerId)) {
                existing.lastRxMs = System.currentTimeMillis()
                return
            }
            teardown(existing, "peer restarted")
        }
        if (linksByNode.size >= MESH_MAX_LINKS) {
            Log.w(TAG, "mesh link cap $MESH_MAX_LINKS reached; dropping node $node")
            return
        }
        val isGreater = meshKeepGreaterLeg(nodeIdGreater(myId, peerId))
        val link = MeshLink(mint(), node, peerId, session, isGreater, System.currentTimeMillis())
        link.up = true
        link.surfaced = true
        linksByNode[node] = link
        linksByLinkId[link.linkId] = link
        Log.i(TAG, "mesh hello-recv peer=${link.peerShort} node=$node greater=$isGreater")
        // Answer with a unicast HELLO so the peer learns us even if it missed our broadcast beacon.
        shipFrame(MeshFrame.hello(myId, isGreater, sessionId), node)
        sink?.linkUp(link.linkId, link.role, peerId)
    }

    // ---- Outbound -------------------------------------------------------------------------------------

    private fun shipFrame(frame: ByteArray, dest: Long) {
        val msgId = nextMsgId; nextMsgId = (nextMsgId + 1) and 0xffff
        val frags = meshFragment(frame, msgId) ?: run {
            Log.w(TAG, "mesh frame too large to fragment (${frame.size} bytes)"); return
        }
        val from = myNodeNum ?: 0L
        for (frag in frags) {
            val id = nextPktId; nextPktId = (nextPktId + 1) and 0xffffffffL
            val generation = radioGeneration ?: return
            radio.sendToRadio(MeshtasticProto.encodeToRadioPacket(from, dest, id, 3, frag), generation)
        }
    }

    private fun broadcastHello() {
        shipFrame(MeshFrame.hello(myId, false, sessionId), MESH_BROADCAST_ADDR)
        lastBeaconMs = System.currentTimeMillis()
    }

    // ---- Maintenance (beacon, per-link keepalive, dead reap) ------------------------------------------

    private fun runMaintenance(now: Long) {
        if (stopped) return
        reassembler.evictStale(now)
        if (now - lastBeaconMs >= MESH_PING_MS) broadcastHello()
        for (link in ArrayList(linksByNode.values)) {
            if (now - link.lastRxMs > MESH_DEAD_MS) { teardown(link, "liveness DEAD"); continue }
            if (now - link.lastPingMs >= MESH_PING_MS) {
                link.lastPingMs = now
                link.txSeq += 1
                shipFrame(MeshFrame.ping(link.txSeq, now), link.nodeNum)
            }
        }
    }

    // ---- Teardown -------------------------------------------------------------------------------------

    private fun teardown(link: MeshLink, why: String) {
        linksByNode.remove(link.nodeNum)
        linksByLinkId.remove(link.linkId)
        reassembler.forget(link.nodeNum)
        Log.i(TAG, "mesh link-down ($why) peer=${link.peerShort} node=${link.nodeNum}")
        if (link.surfaced) sink?.linkDown(link.linkId)
    }

    private fun mint(): Long { val id = nextLinkId; nextLinkId += 1; return id }

    private fun submit(block: () -> Unit) {
        try { work.execute { runCatching { block() } } } catch (_: RejectedExecutionException) {}
    }

    // ---- Test seams (bearer-meshtastic unit tests) ----------------------------------------------------
    // These run the REAL production paths on the work thread with a fake radio + injected clock, mirroring
    // the Apple DEBUG seams. They add NO behavior.

    /** Block until the work queue drains, so a test observes the effect of prior events. */
    internal fun awaitIdle() {
        val done = java.util.concurrent.CountDownLatch(1)
        work.execute { done.countDown() }
        done.await(2, TimeUnit.SECONDS)
    }

    internal fun maintenanceSchedulesForTest(): Int {
        awaitIdle()
        return work.queue.count { it is java.util.concurrent.ScheduledFuture<*> && !it.isCancelled && !it.isDone }
    }
    internal fun runMaintenanceForTest(nowMs: Long) { submit { runMaintenance(nowMs) }; awaitIdle() }
    internal fun linkCountForTest(): Int { awaitIdle(); return linksByNode.size }
    internal fun isAuthenticatedForTest(link: Long): Boolean { awaitIdle(); return linksByLinkId[link]?.authenticated == true }
    internal fun myNodeNumForTest(): Long? { awaitIdle(); return myNodeNum }
}

