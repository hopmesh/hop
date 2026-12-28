package sh.hopme

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/**
 * cov/kotlin: end-to-end through [HopRuntime] + a [Bearer] (parity with Smoke.runtimeSmoke / the
 * Swift RuntimeSmoke). Exercises register/start/pump/tick/stop and the inner anonymous LinkSink that
 * binds the BearerManager's global LinkId space to the node, plus transportNameOf. Skips (assumeLibhop)
 * when libhop isn't built.
 */
class HopRuntimeIntegrationTest {

    /** A trivial in-memory bearer: links up with a fixed partner; send hands bytes straight to it. */
    private class LoopbackBearer(private val dialer: Boolean, override val preauthDeadlineMs: Long = 10_000) : Bearer {
        override var sink: LinkSink? = null
        override val transportName = "LOOP"
        var partner: LoopbackBearer? = null
        var closed = 0
        var authenticated = 0
        override fun start() = sink?.linkUp(1, if (dialer) HopRole.DIALER else HopRole.ACCEPTOR, ByteArray(0)) ?: Unit
        override fun stop() = sink?.linkDown(1) ?: Unit
        override fun send(bytes: ByteArray, link: Long) { partner?.sink?.linkBytes(1, bytes) } // out on A == in on B
        override fun close(link: Long) { closed++; sink?.linkDown(link) }
        override fun authenticated(link: Long) { authenticated++ }
    }

    @Test
    fun runtimeReconcilesRealLinksBeforeTheirDeadlines() {
        assumeLibhop()
        var now = 1_700_000_000_000L
        val a = LoopbackBearer(true)
        val b = LoopbackBearer(false)
        val pending = LoopbackBearer(true)
        val slow = LoopbackBearer(true, 20_000)
        a.partner = b; b.partner = a
        val rtA = HopRuntime(HopNode.ephemeral(), clockMs = { now })
        val rtB = HopRuntime(HopNode.ephemeral(), clockMs = { now })
        val downstream = rtA.bearers.sink!!
        val downs = ArrayList<Long>()
        rtA.bearers.sink = object : LinkSink {
            override fun linkUp(link: Long, role: HopRole, peerId: ByteArray) = downstream.linkUp(link, role, peerId)
            override fun linkBytes(link: Long, bytes: ByteArray) = downstream.linkBytes(link, bytes)
            override fun linkDown(link: Long) { downs.add(link); downstream.linkDown(link) }
        }
        try {
            rtA.tick(now); rtB.tick(now)
            rtA.register(a); rtA.register(pending); rtA.register(slow); rtB.register(b)
            rtA.start(); rtB.start()
            repeat(30) { rtA.pump(); rtB.pump() }
            assertTrue(rtA.node.isLinkUp(1_000_000))
            assertTrue(rtB.node.isLinkUp(1_000_000))
            assertFalse(rtA.node.isLinkUp(1_000_001))
            assertTrue(rtA.bearers.securedTransports().isEmpty())
            assertEquals(0, a.authenticated)

            now += 10_000
            rtA.tick(now); rtB.tick(now)
            assertEquals(0, a.closed)
            assertEquals(1, a.authenticated)
            assertEquals(1, b.authenticated)
            assertEquals(1, pending.closed)
            assertEquals(0, slow.closed)
            assertEquals(listOf(1_000_001L), downs)
            assertEquals(mapOf("LOOP" to 1), rtA.bearers.securedTransports())
            assertEquals(null, rtA.bearers.transportNameOf(1_000_001))

            now += 2_000
            rtA.bearers.checkPreauthDeadlines(now, deadlineMs = 12_000)
            assertEquals(1, slow.closed)
            assertEquals(listOf(1_000_001L, 1_000_002L), downs)
            rtA.tick(now); rtB.tick(now)
            assertTrue(rtA.node.isLinkUp(1_000_000))
            rtA.node.linkDown(1_000_000)
            rtA.tick(now + 1)
            assertEquals(1, a.closed)
            assertEquals(listOf(1_000_001L, 1_000_002L, 1_000_000L), downs)
            assertFalse(rtA.node.isLinkUp(1_000_000))
            assertTrue(rtA.bearers.securedTransports().isEmpty())
            assertEquals(null, rtA.bearers.transportNameOf(1_000_000))
        } finally {
            rtA.stop(); rtB.stop()
            rtA.node.close(); rtB.node.close()
        }
    }

    @Test
    fun deadlineSweepNotifiesEveryLinkWhenCloseThrows() {
        val manager = BearerManager(clockMs = { 0L })
        val downs = ArrayList<Long>()
        var closes = 0
        manager.sink = object : LinkSink {
            override fun linkUp(link: Long, role: HopRole, peerId: ByteArray) {}
            override fun linkBytes(link: Long, bytes: ByteArray) {}
            override fun linkDown(link: Long) { downs.add(link) }
        }
        repeat(2) {
            val bearer = object : Bearer {
                override var sink: LinkSink? = null
                override val transportName = "FAIL"
                override fun start() { sink?.linkUp(1, HopRole.DIALER, ByteArray(0)) }
                override fun stop() {}
                override fun send(bytes: ByteArray, link: Long) {}
                override fun close(link: Long) { closes++; error("close failed") }
            }
            manager.register(bearer)
        }
        manager.start()
        manager.checkPreauthDeadlines(10_000)
        assertEquals(2, closes)
        assertEquals(setOf(1L, 2L), downs.toSet())
        assertEquals(2, downs.size)
    }

    @Test
    fun runtimeDeliversThroughABearerAndReportsTransport() {
        assumeLibhop()
        val bA = LoopbackBearer(dialer = true)
        val bB = LoopbackBearer(dialer = false)
        bA.partner = bB
        bB.partner = bA

        val rtA = HopRuntime(HopNode.ephemeral())
        val rtB = HopRuntime(HopNode.ephemeral())
        try {
            var now = 1_700_000_000_000L
            rtA.tick(now); rtB.tick(now)
            rtA.node.publishPrekey(); rtB.node.publishPrekey()
            val bAddr = assertNotNull(rtA.node.learnContactCode(rtB.node.contactCode()))
            assertNotNull(rtB.node.learnContactCode(rtA.node.contactCode()))
            rtA.register(bA); rtB.register(bB)
            rtA.start(); rtB.start()

            fun pump(rounds: Int, done: () -> Boolean = { false }): Boolean {
                repeat(rounds) {
                    rtA.pump(); rtB.pump()
                    now += 100; rtA.tick(now); rtB.tick(now)
                    if (done()) return true
                }
                return done()
            }

            pump(50) // handshake + prekey gossip
            val text = "hello through Kotlin HopRuntime + a Bearer"
            val id = rtA.node.send(bAddr, body = text.toByteArray(), requestAck = true)
            assertNotNull(id)

            var got: HopMessage? = null
            var accepted = false
            val ok = pump(400) {
                rtB.node.pollInbox { got = it }
                if (!accepted) got?.let { accepted = rtB.node.acceptInbox(it.id) }
                got != null && rtA.node.delivered(id!!)
            }
            assertTrue(ok, "the runtime + bearer should deliver and ack")
            assertTrue(accepted, "the host accepted the persisted message")
            assertEquals(text, String(got!!.body))

            // The BearerManager minted a process-global LinkId (base 1_000_000) and knows its transport.
            assertEquals("LOOP", rtB.bearers.transportNameOf(1_000_000))

            rtA.stop(); rtB.stop()
        } finally {
            rtA.node.close(); rtB.node.close()
        }
    }
}
