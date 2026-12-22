package sh.hopme.bearers.meshtastic

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import sh.hopme.HopRole
import sh.hopme.BearerManager
import sh.hopme.LinkSink

// Drives the full MeshtasticBearer state machine against a fake radio: connect handshake, discovery via
// HELLO, reassembly of inbound DATA, outbound fragmentation, keepalive PING/PONG, and the dead-link reap.
// No Meshtastic hardware and no real BLE: the radio seam is faked, so only the state machine runs.
//
// Runs under Robolectric so android.util.Log is shadowed (MeshtasticBearer logs on every lifecycle edge:
// start, radio connect, hello-recv, link-down). The pure wire codec has no Android dependency at all and
// is covered by MeshtasticWireTest as a plain JVM test.
@RunWith(RobolectricTestRunner::class)
class MeshtasticBearerTest {
    private val myId = byteArrayOf(0x80.toByte()) + ByteArray(15)
    private val peerId = byteArrayOf(0x01) + ByteArray(15)
    private val peerNode = 4242L

    private class FakeRadio : MeshtasticRadio {
        override var onConnect: ((Long) -> Unit)? = null
        override var onDisconnect: ((Long) -> Unit)? = null
        override var onFromRadio: ((Long, ByteArray) -> Unit)? = null
        var generation = 0L
        val sent = ArrayList<ByteArray>()
        val pending = ArrayList<Pair<Long, ByteArray>>()
        var deferWrites = false
        @Volatile var started = false
        var stopped = false
        var beforeStop: (() -> Unit)? = null
        var onStart: (() -> Unit)? = null
        override fun start() { started = true; onStart?.invoke() }
        override fun stop() { beforeStop?.invoke(); started = false; stopped = true }
        override fun sendToRadio(bytes: ByteArray, generation: Long) {
            if (deferWrites) pending.add(generation to bytes)
            else if (generation == this.generation) sent.add(bytes)
        }
        fun flush() {
            pending.filter { it.first == generation }.forEach { sent.add(it.second) }
            pending.clear()
        }

        fun fireConnect() { generation++; onConnect?.invoke(generation) }
        fun fireDisconnect() = onDisconnect?.invoke(generation)
        fun deliverMyNodeNum(num: Long) {
            val info = ProtoWriter().varintField(1, num)
            onFromRadio?.invoke(generation, ProtoWriter().bytesField(3, info.toBytes()).toBytes())
        }
        fun deliverHopPacket(from: Long, payload: ByteArray) {
            val pkt = ProtoWriter().fixed32Field(1, from).bytesField(4, MeshtasticProto.encodeData(payload))
            onFromRadio?.invoke(generation, ProtoWriter().bytesField(2, pkt.toBytes()).toBytes())
        }
        fun clearSent() = sent.clear()
    }

    private class RecordingSink : LinkSink {
        data class Up(val link: Long, val dialer: Boolean, val peer: ByteArray)
        val ups = ArrayList<Up>()
        val bytesEvents = ArrayList<Pair<Long, ByteArray>>()
        val downs = ArrayList<Long>()
        override fun linkUp(link: Long, role: HopRole, peerId: ByteArray) {
            ups.add(Up(link, role == HopRole.DIALER, peerId))
        }
        override fun linkBytes(link: Long, bytes: ByteArray) { bytesEvents.add(link to bytes) }
        override fun linkDown(link: Long) { downs.add(link) }
    }

    // ---- decode helpers: reconstruct the frames the bearer transmitted --------------------------------

    private fun toRadioFragment(bytes: ByteArray): Pair<Long, ByteArray>? {
        val r = ProtoReader(bytes)
        val (field, wire) = r.readTag() ?: return null
        if (field != 1 || wire != 2) return null
        val pkt = r.readBytes() ?: return null
        val pr = ProtoReader(pkt)
        var to = 0L
        var data: ByteArray? = null
        while (true) {
            val (f, w) = pr.readTag() ?: break
            when {
                f == 2 && w == 5 -> to = pr.readFixed32() ?: 0L
                f == 4 && w == 2 -> data = pr.readBytes()
                else -> if (!pr.skip(w)) break
            }
        }
        val d = data ?: return null
        val payload = MeshtasticProto.decodeHopData(d) ?: return null
        return to to payload
    }

    private fun allFrames(sends: List<ByteArray>): List<Pair<Long, ByteArray>> {
        data class P(val count: Int, val chunks: HashMap<Int, ByteArray>, val to: Long)
        val partial = HashMap<String, P>()
        val out = ArrayList<Pair<Long, ByteArray>>()
        for (s in sends) {
            val (to, frag) = toRadioFragment(s) ?: continue
            val h = MeshFragHeader.parse(frag) ?: continue
            val key = "$to-${h.msgId}"
            val p = partial.getOrPut(key) { P(h.count, HashMap(), to) }
            p.chunks[h.index] = h.chunk
            if (p.chunks.size == p.count) {
                val body = ArrayList<Byte>()
                for (i in 0 until p.count) p.chunks[i]?.forEach { body.add(it) }
                out.add(to to body.toByteArray())
                partial.remove(key)
            }
        }
        return out
    }

    private fun frameTo(dest: Long, sends: List<ByteArray>): ByteArray? =
        allFrames(sends).firstOrNull { it.first == dest }?.second

    // ---- fixtures -------------------------------------------------------------------------------------

    private fun makeBearer(): Triple<MeshtasticBearer, FakeRadio, RecordingSink> {
        val radio = FakeRadio()
        val bearer = MeshtasticBearer(myId, radio)
        val sink = RecordingSink()
        bearer.sink = sink
        bearer.start()
        bearer.awaitIdle()
        return Triple(bearer, radio, sink)
    }

    private fun connect(bearer: MeshtasticBearer, radio: FakeRadio) {
        radio.fireConnect()
        radio.deliverMyNodeNum(7L)
        bearer.awaitIdle()
    }

    private fun deliverFrame(bearer: MeshtasticBearer, radio: FakeRadio, frame: ByteArray) {
        for (frag in meshFragment(frame, 55)!!) radio.deliverHopPacket(peerNode, frag)
        bearer.awaitIdle()
    }

    private fun bringLinkUp(bearer: MeshtasticBearer, radio: FakeRadio) {
        connect(bearer, radio)
        radio.clearSent()
        deliverFrame(bearer, radio, MeshFrame.hello(peerId, false))
    }

    // ---- tests ----------------------------------------------------------------------------------------

    @Test fun rapidRestartWaitsForStopAndKeepsOneMaintenanceSchedule() {
        val radio = FakeRadio()
        val bearer = MeshtasticBearer(myId, radio)
        bearer.start()
        bearer.awaitIdle()
        val stopping = java.util.concurrent.CountDownLatch(1)
        val release = java.util.concurrent.CountDownLatch(1)
        val restarted = java.util.concurrent.CountDownLatch(1)
        radio.beforeStop = { stopping.countDown(); release.await() }
        radio.onStart = { restarted.countDown() }
        bearer.stop()
        assertTrue(stopping.await(2, java.util.concurrent.TimeUnit.SECONDS))
        bearer.start()
        try {
            assertFalse(restarted.await(200, java.util.concurrent.TimeUnit.MILLISECONDS))
        } finally {
            release.countDown()
        }
        bearer.awaitIdle()
        radio.beforeStop = null
        radio.onStart = null
        repeat(30) { bearer.stop(); bearer.start() }
        bearer.awaitIdle()
        assertTrue(radio.started)
        assertEquals(1, bearer.maintenanceSchedulesForTest())
        bearer.stop()
    }

    @Test fun authenticatedLinkReceivesCallbackAndSurvivesDeadline() {
        val manager = BearerManager(clockMs = { 1_000L })
        val radio = FakeRadio()
        val bearer = MeshtasticBearer(myId, radio)
        val sink = RecordingSink()
        manager.sink = sink
        manager.register(bearer)
        manager.start(); bearer.awaitIdle()
        radio.fireConnect(); bearer.awaitIdle()
        deliverFrame(bearer, radio, MeshFrame.hello(peerId, false))
        manager.reconcile { true }
        assertTrue(bearer.isAuthenticatedForTest(1L))
        manager.checkPreauthDeadlines(121_000)
        assertTrue(sink.downs.isEmpty())
        assertEquals(1, bearer.linkCountForTest())
        manager.stop()
    }

    @Test fun pendingLinkUsesMeshtasticDeadline() {
        val manager = BearerManager(clockMs = { 1_000L })
        val radio = FakeRadio()
        val bearer = MeshtasticBearer(myId, radio)
        val sink = RecordingSink()
        manager.sink = sink
        manager.register(bearer)
        manager.start()
        bearer.awaitIdle()
        radio.fireConnect()
        bearer.awaitIdle()
        deliverFrame(bearer, radio, MeshFrame.hello(peerId, false))
        assertEquals(1, sink.ups.size)
        manager.checkPreauthDeadlines(11_000)
        manager.checkPreauthDeadlines(120_999)
        assertTrue(sink.downs.isEmpty())
        assertEquals(1, bearer.linkCountForTest())
        manager.checkPreauthDeadlines(121_000)
        bearer.awaitIdle()
        assertEquals(listOf(sink.ups.single().link), sink.downs)
        assertEquals(0, bearer.linkCountForTest())
        manager.stop()
    }

    @Test fun startStartsRadio() {
        val (_, radio, _) = makeBearer()
        assertTrue(radio.started)
    }

    @Test fun connectRequestsConfigAndBeaconsHello() {
        val (bearer, radio, _) = makeBearer()
        radio.fireConnect()
        bearer.awaitIdle()
        assertTrue(radio.sent.any { toRadioFragment(it) == null && it.isNotEmpty() })  // want_config
        val hello = frameTo(MESH_BROADCAST_ADDR, radio.sent)
        assertEquals(M_HELLO, hello!![0].toInt() and 0xff)
        assertArrayEquals(myId, MeshFrame.helloPeerId(hello))
    }

    @Test fun learnsMyNodeNum() {
        val (bearer, radio, _) = makeBearer()
        radio.fireConnect()
        radio.deliverMyNodeNum(99L)
        assertEquals(99L, bearer.myNodeNumForTest())
    }

    @Test fun inboundHelloSurfacesLinkUpAsDialer() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        assertEquals(1, sink.ups.size)
        assertArrayEquals(peerId, sink.ups[0].peer)
        assertTrue(sink.ups[0].dialer)   // we are the greater id -> Noise initiator
        assertEquals(1, bearer.linkCountForTest())
        val reply = frameTo(peerNode, radio.sent)
        assertEquals(M_HELLO, reply!![0].toInt() and 0xff)
        assertArrayEquals(myId, MeshFrame.helloPeerId(reply))
        assertEquals(1, reply[17].toInt())
    }

    @Test fun duplicateHelloDoesNotDoubleSurface() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        deliverFrame(bearer, radio, MeshFrame.hello(peerId, false))
        assertEquals(1, sink.ups.size)
        assertEquals(1, bearer.linkCountForTest())
    }

    @Test fun reconnectCreatesFreshLinkAtBothPeers() {
        val radioA = FakeRadio(); val radioB = FakeRadio()
        val sinkA = RecordingSink(); val sinkB = RecordingSink()
        val a = MeshtasticBearer(myId, radioA, MeshIdSource(session = { 7 }))
        val b = MeshtasticBearer(peerId, radioB, MeshIdSource(session = { 9 }))
        a.sink = sinkA; b.sink = sinkB
        a.start(); b.start(); a.awaitIdle(); b.awaitIdle()
        radioA.fireConnect(); radioB.fireConnect(); a.awaitIdle(); b.awaitIdle()
        val first = radioA.sent.mapNotNull(::toRadioFragment)
        radioB.clearSent()
        first.forEach { radioB.deliverHopPacket(100, it.second) }; b.awaitIdle()
        val reply = radioB.sent.mapNotNull(::toRadioFragment)
        reply.forEach { radioA.deliverHopPacket(200, it.second) }; a.awaitIdle()
        assertEquals(1, sinkA.ups.size)
        assertEquals(1, sinkB.ups.size)
        val oldRemote = sinkB.ups.single().link
        radioA.clearSent()
        radioA.fireDisconnect(); radioA.fireConnect(); a.awaitIdle()
        radioA.sent.mapNotNull(::toRadioFragment).forEach { radioB.deliverHopPacket(100, it.second) }
        b.awaitIdle()
        assertEquals(listOf(oldRemote), sinkB.downs)
        assertEquals(2, sinkB.ups.size)
        assertTrue(oldRemote != sinkB.ups.last().link)
        a.stop(); b.stop()
    }

    @Test fun reconnectFencesOldWritesAndChangesSession() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        val firstHello = allFrames(radio.sent).first { it.first == peerNode }.second
        val oldSession = firstHello[MESH_HELLO_SESSION_OFFSET]
        val oldLink = sink.ups.single().link
        radio.clearSent()
        radio.deferWrites = true
        bearer.send(byteArrayOf(99), oldLink)
        bearer.awaitIdle()
        radio.fireDisconnect()
        radio.fireConnect()
        bearer.awaitIdle()
        radio.flush()
        val frames = allFrames(radio.sent)
        assertTrue(frames.none { it.second[0].toInt() and 0xff == M_DATA })
        val newHello = frames.first { it.second[0].toInt() and 0xff == M_HELLO }.second
        assertTrue(oldSession != newHello[MESH_HELLO_SESSION_OFFSET])
        assertEquals(listOf(oldLink), sink.downs)
    }

    @Test fun deterministicIdsReachOutboundFrames() {
        val radio = FakeRadio()
        val bearer = MeshtasticBearer(myId, radio, MeshIdSource(message = 0x1234, packet = 0x12345678, session = { 37 }))
        bearer.start(); bearer.awaitIdle()
        radio.fireConnect(); bearer.awaitIdle()
        val frame = radio.sent.first { toRadioFragment(it) != null }
        val outer = ProtoReader(frame); outer.readTag()
        val packet = ProtoReader(outer.readBytes()!!)
        var packetId: Long? = null
        while (true) {
            val (field, wire) = packet.readTag() ?: break
            if (field == 6 && wire == 5) packetId = packet.readFixed32()
            else assertTrue(packet.skip(wire))
        }
        val fragment = toRadioFragment(frame)!!.second
        assertEquals(0x12345678L, packetId)
        assertEquals(0x12, fragment[0].toInt() and 0xff)
        assertEquals(0x34, fragment[1].toInt() and 0xff)
        assertEquals(37, fragment[MESH_FRAG_HEADER + MESH_HELLO_SESSION_OFFSET].toInt() and 0xff)
    }

    @Test fun peerDropClosesWithoutReply() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        val old = sink.ups.single().link
        radio.clearSent()
        deliverFrame(bearer, radio, MeshFrame.hello(peerId, false, 0))
        assertEquals(listOf(old), sink.downs)
        assertTrue(radio.sent.isEmpty())
        assertEquals(0, bearer.linkCountForTest())
    }

    @Test fun restartedPeerGetsNewLinkId() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        val old = sink.ups.single().link
        deliverFrame(bearer, radio, MeshFrame.hello(peerId, false, 2))
        assertEquals(listOf(old), sink.downs)
        assertEquals(2, sink.ups.size)
        assertTrue(old != sink.ups.last().link)
    }

    @Test fun changedIdentityAndLocalCloseSendCorrectHello() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        val old = sink.ups.single().link
        radio.clearSent()
        deliverFrame(bearer, radio, MeshFrame.hello(peerId, false))
        assertTrue(radio.sent.isEmpty())
        val changed = byteArrayOf(2) + ByteArray(15)
        deliverFrame(bearer, radio, MeshFrame.hello(changed, false, 1))
        assertEquals(listOf(old), sink.downs)
        assertEquals(2, sink.ups.size)
        assertEquals(1, allFrames(radio.sent).count { it.first == peerNode })
        radio.clearSent()
        bearer.close(sink.ups.last().link); bearer.awaitIdle()
        val dropped = frameTo(peerNode, radio.sent)!!
        assertEquals(0, dropped[MESH_HELLO_SESSION_OFFSET].toInt())
    }

    @Test fun inboundDataSurfacesBytes() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        val payload = ByteArray(350) { (it and 0xff).toByte() }
        deliverFrame(bearer, radio, MeshFrame.data(payload))
        assertEquals(1, sink.bytesEvents.size)
        assertArrayEquals(payload, sink.bytesEvents[0].second)
    }

    @Test fun dataBeforeLinkUpDropped() {
        val (bearer, radio, sink) = makeBearer()
        connect(bearer, radio)
        deliverFrame(bearer, radio, MeshFrame.data(byteArrayOf(1, 2, 3)))
        assertTrue(sink.bytesEvents.isEmpty())
    }

    @Test fun fiveBearerFragmentsWriteInOrderThroughSession() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        radio.clearSent()
        val payload = ByteArray(999) { it.toByte() }
        bearer.send(payload, sink.ups.single().link)
        bearer.awaitIdle()
        val packets = radio.sent.toList()
        assertEquals(5, packets.size)
        val expected = meshFragment(MeshFrame.data(payload), 0)!!
        val port = object : MeshRadioPort {
            var busy: String? = null
            val writes = mutableListOf<ByteArray>()
            override fun write(bytes: ByteArray): Boolean {
                check(busy == null); busy = "write"; writes.add(bytes); return true
            }
            override fun read(): Boolean { check(busy == null); busy = "read"; return true }
            override fun schedule(delayMs: Long, action: () -> Unit) {}
            override fun received(bytes: ByteArray) {}
            override fun failed() { fail("session failed") }
        }
        val session = MeshRadioSession(port)
        session.send(MeshtasticProto.encodeWantConfig(9), 9)
        port.busy = null; session.written(true)
        port.busy = null; session.readComplete(byteArrayOf(), true)
        packets.forEach { session.send(it) }
        for (i in packets.indices) {
            assertEquals("write", port.busy)
            assertArrayEquals(packets[i], port.writes[i + 1])
            val fragment = toRadioFragment(port.writes[i + 1])!!.second
            assertEquals(i, fragment[2].toInt() and 0xff)
            assertEquals(5, fragment[3].toInt() and 0xff)
            assertArrayEquals(expected[i].copyOfRange(2, expected[i].size), fragment.copyOfRange(2, fragment.size))
            port.busy = null; session.written(true)
            assertEquals("read", port.busy)
            port.busy = null; session.readComplete(byteArrayOf(), true)
        }
    }

    @Test fun sendFragmentsToPeer() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        val link = sink.ups[0].link
        radio.clearSent()
        val payload = ByteArray(500) { (it and 0xff).toByte() }
        bearer.send(payload, link)
        bearer.awaitIdle()
        assertTrue(allFrames(radio.sent).all { it.first == peerNode })
        val body = frameTo(peerNode, radio.sent)!!
        assertEquals(M_DATA, body[0].toInt() and 0xff)
        assertArrayEquals(payload, body.copyOfRange(1, body.size))
    }

    @Test fun pingElicitsPong() {
        val (bearer, radio, _) = makeBearer()
        bringLinkUp(bearer, radio)
        radio.clearSent()
        deliverFrame(bearer, radio, MeshFrame.ping(3L, 1000L))
        val pong = frameTo(peerNode, radio.sent)
        assertEquals(M_PONG, pong!![0].toInt() and 0xff)
    }

    @Test fun maintenanceReapsDeadLink() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        val link = sink.ups[0].link
        bearer.runMaintenanceForTest(System.currentTimeMillis() + MESH_DEAD_MS + 5000)
        assertEquals(listOf(link), sink.downs)
        assertEquals(0, bearer.linkCountForTest())
    }

    @Test fun maintenancePingsLiveLink() {
        val (bearer, radio, _) = makeBearer()
        bringLinkUp(bearer, radio)
        radio.clearSent()
        bearer.runMaintenanceForTest(System.currentTimeMillis() + MESH_PING_MS + 1000)
        assertTrue(allFrames(radio.sent).any { it.first == peerNode && (it.second[0].toInt() and 0xff) == M_PING })
    }

    @Test fun stopTearsDownLinks() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        bearer.stop()
        Thread.sleep(50)
        assertTrue(radio.stopped)
        assertEquals(1, sink.downs.size)
    }

    @Test fun radioDisconnectTearsDownLinks() {
        val (bearer, radio, sink) = makeBearer()
        bringLinkUp(bearer, radio)
        radio.fireDisconnect()
        bearer.awaitIdle()
        assertEquals(1, sink.downs.size)
        assertNull(bearer.myNodeNumForTest())
    }

    @Test fun selfHelloEchoIgnored() {
        val (bearer, radio, sink) = makeBearer()
        connect(bearer, radio)
        deliverFrame(bearer, radio, MeshFrame.hello(myId, false))
        assertEquals(0, bearer.linkCountForTest())
        assertTrue(sink.ups.isEmpty())
    }

    @Test fun roguePeripheralCannotCreateUnboundedSyntheticPeers() {
        val (bearer, radio, sink) = makeBearer()
        connect(bearer, radio)

        for (i in 1..50) {
            val syntheticNode = 10000L + i
            val peer = ByteArray(16) { i.toByte() }
            val hello = MeshFrame.hello(peer, false)
            val frags = meshFragment(hello, i)!!
            assertEquals(1, frags.size)
            radio.deliverHopPacket(syntheticNode, frags[0])
        }
        bearer.awaitIdle()

        assertTrue("links must be capped at MESH_MAX_LINKS (32)", bearer.linkCountForTest() <= 32)
        assertTrue("sink ups must be capped at MESH_MAX_LINKS (32)", sink.ups.size <= 32)
    }
    @Test fun discoveryUsesCurrentSelectionAndNeverConnectsInventory() {
        val selection = MeshRadioSelection()
        var connections = 0
        fun discover(id: String, bonded: Boolean = true, inventory: Boolean = false) =
            selection.discovered(id, bonded, true, inventory) { connections++ }
        val old = "11:22:33:AA:BB:CC"
        selection.set(old)
        discover(old, inventory = true)
        discover("99:88:77:66:55:44")
        discover(old, bonded = false)
        selection.set(null)
        discover(old)
        selection.set("99:88:77:66:55:44")
        discover(old)
        discover("99:88:77:66:55:44")
        assertEquals(1, connections)
    }

}
