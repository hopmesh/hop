package sh.hopme

import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import partsDesk

/** [HopRuntime.on] and [HopRuntime.request] over two real nodes joined in memory. */
class RequestsTest {

    private class Wire(private val role: HopRole) : Bearer {
        override var sink: LinkSink? = null
        override val transportName = "WIRE"
        var far: Wire? = null
        override fun start() { sink?.linkUp(1, role, ByteArray(0)) }
        override fun stop() { sink?.linkDown(1) }
        override fun send(bytes: ByteArray, link: Long) { far?.sink?.linkBytes(1, bytes) }
    }

    /** Server and client on a fake clock, 100 ms a step. */
    private class Mesh(executor: Executor?) : AutoCloseable {
        @Volatile var now = 1_700_000_000_000L
        val server = runtime(executor)
        val client = runtime(executor)
        val errors = CopyOnWriteArrayList<Throwable>()
        var serverOpen = true

        private fun runtime(executor: Executor?): HopRuntime =
            if (executor == null) HopRuntime(HopNode.ephemeral(), clockMs = { now })
            else HopRuntime(HopNode.ephemeral(), clockMs = { now }, handlerExecutor = executor)

        init {
            server.onError = { errors.add(it) }
            client.onError = { errors.add(it) }
            val a = Wire(HopRole.ACCEPTOR)
            val b = Wire(HopRole.DIALER)
            a.far = b
            b.far = a
            server.register(a)
            client.register(b)
            server.start()
            client.start()
            run(30)
        }

        val code: String = server.node.contactCode()

        fun step() {
            if (serverOpen) server.tick(now)
            client.tick(now)
            if (serverOpen) server.pump()
            client.pump()
            now += 100
        }

        fun run(steps: Int) = repeat(steps) { step() }

        fun until(what: String, done: () -> Boolean) {
            repeat(2_000) {
                if (done()) return
                step()
                Thread.sleep(1)
            }
            throw AssertionError("never happened: $what")
        }

        fun call(service: String, body: String = "", timeoutMs: Long = 600_000): Result<HopReply> {
            var got: Result<HopReply>? = null
            client.request(code, service, "go", body, timeoutMs) { got = it }
            until("a reply from $service") { got != null }
            return got!!
        }

        /** Requests still queued at the server, as a host polling by hand sees them. */
        fun queuedRequests(): Int = count { server.node.pollServiceRequestsAccepting { _ -> it(); false } }

        fun queuedResponses(): Int = count { client.node.pollServiceResponses { _ -> it() } }

        private fun count(poll: (() -> Unit) -> Unit): Int {
            var n = 0
            poll { n++ }
            return n
        }

        override fun close() {
            client.stop()
            if (serverOpen) server.stop()
            client.node.close()
            server.node.close()
        }
    }

    private val meshes = ArrayList<Mesh>()

    /** By default handlers run inline on the pump, which keeps the steps exact. */
    private fun mesh(executor: Executor? = Executor { it.run() }): Mesh {
        assumeLibhop()
        return Mesh(executor).also { meshes.add(it) }
    }

    @AfterTest
    fun closeMeshes() = meshes.forEach { it.close() }

    @Test
    fun aReturnedReplyReachesACallerByContactCodeAddressOrBytes() {
        val m = mesh()
        m.server.on("echo") { request -> HopReply(201, "${request.method} ${request.text}") }

        val byCode = m.call("echo", "one").getOrThrow()
        assertEquals(HopReply(201, "go one"), byCode)
        assertEquals(byCode.hashCode(), HopReply(201, "go one").hashCode())
        assertEquals(201, byCode.status)
        assertEquals("go one", byCode.text)

        val replies = ArrayList<HopReply>()
        val address = m.server.node.address()
        m.client.request(HopAddress.base58(address), "echo", "go", "two".toByteArray()) { replies.add(it.getOrThrow()) }
        m.client.request(address, "echo", "go", "three".toByteArray()) { replies.add(it.getOrThrow()) }
        m.until("both replies") { replies.size == 2 }
        assertEquals(setOf("go two", "go three"), replies.map { it.text }.toSet())
        assertEquals(0, m.queuedRequests())
        assertEquals(0, m.queuedResponses())
    }

    @Test
    fun moreCallsThanTheQueueHoldsAllSucceed() {
        val m = mesh()
        m.server.on("echo") { HopReply(it.args) }
        repeat(80) { assertEquals("$it", m.call("echo", "$it").getOrThrow().text) }
    }

    @Test
    fun nullIsNoContent() {
        val m = mesh()
        m.server.on("quiet") { null }
        assertEquals(HopReply(204, ByteArray(0)), m.call("quiet").getOrThrow())
        assertFailsWith<IllegalArgumentException> { HopReply(70_000, "") }
    }

    @Test
    fun anUnknownServiceIs404AfterTwoSecondsAndAGoodCallStillWorks() {
        val m = mesh()
        m.server.on("echo") { HopReply(it.args) }
        val started = m.now
        assertEquals(HopReply(404, "no such service"), m.call("missing").getOrThrow())
        assertTrue(m.now - started >= 2_000, "404 came early")

        val missing = ArrayList<Int>()
        // As many as one sender may have queued: the 404s must free every slot.
        repeat(64) { m.client.request(m.code, "missing", "go", "") { missing.add(it.getOrThrow().status) } }
        m.until("sixty-four 404s") { missing.size == 64 }
        assertEquals(setOf(404), missing.toSet())
        assertEquals("still here", m.call("echo", "still here").getOrThrow().text)
        assertEquals(0, m.queuedRequests())
    }

    @Test
    fun aHandlerRegisteredInTimeAnswersInsteadOf404() {
        val m = mesh()
        m.server.on("other") { null }
        var got: Result<HopReply>? = null
        m.client.request(m.code, "late", "go", "") { got = it }
        m.run(10)
        assertEquals(1, m.queuedRequests())
        m.server.on("late") { HopReply("made it") }
        m.until("the late handler's reply") { got != null }
        assertEquals("made it", got!!.getOrThrow().text)
    }

    @Test
    fun aFailingHandlerGetsThreeAttemptsThen500WithoutTheExceptionText() {
        val m = mesh()
        val attempts = ArrayList<Long>()
        m.server.on("broken") {
            attempts.add(m.now)
            error("secret detail")
        }
        val reply = m.call("broken").getOrThrow()
        assertEquals(HopReply(500, "the handler failed"), reply)
        assertEquals(3, attempts.size)
        assertEquals(100, attempts[1] - attempts[0], "second attempt on the next pump")
        assertTrue(attempts[2] - attempts[1] >= 1_000, "third attempt after a second")
        assertEquals(3, m.errors.size)
        m.run(30)
        assertEquals(3, attempts.size)
    }

    @Test
    fun aReplyLibhopRefusesIsReportedOnceAndNotRerun() {
        val m = mesh()
        val runs = AtomicInteger()
        m.server.on("huge") {
            runs.incrementAndGet()
            HopReply(ByteArray(17 * 1024 * 1024))
        }
        assertEquals(HopReply(500, "the handler failed"), m.call("huge").getOrThrow())
        m.run(20)
        assertEquals(1, runs.get())
        assertEquals(1, m.errors.size)
    }

    @Test
    fun aSlowHandlerRunsOnceOffThePump() {
        val m = mesh(executor = null)
        val runs = AtomicInteger()
        val release = CountDownLatch(1)
        m.server.on("slow") {
            runs.incrementAndGet()
            release.await(10, TimeUnit.SECONDS)
            HopReply("done")
        }
        var got: Result<HopReply>? = null
        m.client.request(m.code, "slow", "go", "", 600_000) { got = it }
        m.until("the handler to start") { runs.get() == 1 }
        m.run(50) // five seconds of pumping while it is still working
        assertEquals(1, runs.get())
        release.countDown()
        m.until("the reply") { got != null }
        assertEquals("done", got!!.getOrThrow().text)
        assertEquals(1, runs.get())
    }

    @Test
    fun aHandlerCanCallAnotherEndpointBeforeReplying() {
        val m = mesh(executor = null)
        m.client.on("stock") { HopReply("5") }
        val clientCode = m.client.node.contactCode()
        m.server.on("order") {
            val answered = CountDownLatch(1)
            var stock = ""
            m.server.request(clientCode, "stock", "count", "") { result ->
                stock = result.getOrThrow().text
                answered.countDown()
            }
            check(answered.await(10, TimeUnit.SECONDS))
            HopReply("$stock left")
        }
        assertEquals("5 left", m.call("order").getOrThrow().text)
    }

    @Test
    fun aTimeoutCarriesTheIdDoesNotCancelAndTheLateReplyIsDropped() {
        val m = mesh()
        var got: Result<HopReply>? = null
        // No handler yet: nothing reads the request, so it just waits at the server.
        val id = m.client.request(m.code, "later", "go", "", timeoutMs = 500) { got = it }
        m.until("the timeout") { got != null }
        val timeout = assertIs<HopTimeoutException>(got!!.exceptionOrNull())
        assertContentEquals(id, timeout.requestId)
        assertEquals(1, m.queuedRequests(), "the request is not cancelled")

        got = null
        val handled = AtomicInteger()
        m.server.on("later") {
            handled.incrementAndGet()
            HopReply("too late")
        }
        m.run(30)
        assertEquals(1, handled.get())
        assertEquals(null, got, "the callback runs once")
        assertEquals(0, m.queuedResponses(), "the late reply was accepted and dropped")
    }

    @Test
    fun responsesAHostSentByHandStayQueuedForIt() {
        val m = mesh()
        m.server.on("echo") { HopReply(it.args) }
        val mine = assertNotNull(
            m.client.node.sendServiceRequest(m.client.node.learnContactCode(m.code)!!, "echo", "go", "by hand".toByteArray()),
        )
        assertEquals("by runtime", m.call("echo", "by runtime").getOrThrow().text)
        m.run(10)
        val queued = ArrayList<HopServiceResponse>()
        m.client.node.pollServiceResponses { queued.add(it) }
        assertEquals(1, queued.size)
        assertContentEquals(mine, queued[0].forRequestId)
        assertEquals("by hand", String(queued[0].body))
    }

    @Test
    fun aRuntimeWithNoHandlerLeavesRequestsForTheHost() {
        val m = mesh()
        var got: Result<HopReply>? = null
        m.client.request(m.code, "manual", "go", "hi", 600_000) { got = it }
        m.run(40) // well past the 404 delay
        var request: HopServiceRequest? = null
        m.server.node.pollServiceRequestsAccepting { request = it; false }
        val r = assertNotNull(request)
        assertTrue(m.server.node.sendServiceResponse(r.from, r.requestId, 200, r.args))
        m.until("the hand-written reply") { got != null }
        assertEquals("hi", got!!.getOrThrow().text)
    }

    @Test
    fun aRequestBeforeTheFirstTickIsSent() {
        assumeLibhop()
        val server = HopNode.ephemeral()
        val client = HopRuntime(HopNode.ephemeral())
        try {
            assertEquals(32, client.request(server.contactCode(), "s", "m", "") {}.size)
        } finally {
            client.node.close()
            server.close()
        }
    }

    @Test
    fun badDestinationsAndAClosedNodeFailAtOnce() {
        val m = mesh()
        assertFailsWith<IllegalArgumentException> { m.client.request("hop2:nonsense", "s", "m", "") {} }
        assertFailsWith<IllegalArgumentException> { m.client.request("not an address", "s", "m", "") {} }
        HopNode.ephemeral().use { stranger ->
            assertFailsWith<UnknownIdentity> { m.client.request(stranger.address(), "s", "m", ByteArray(0)) {} }
        }
        val closed = HopRuntime(HopNode.ephemeral())
        closed.node.close()
        assertFailsWith<IllegalStateException> { closed.request(m.code, "s", "m", "") {} }
    }

    @Test
    fun closingTheNodeWhileAHandlerRunsIsReportedNotFatal() {
        val m = mesh(executor = null)
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        m.server.on("slow") {
            started.countDown()
            release.await(10, TimeUnit.SECONDS)
            HopReply("too late")
        }
        m.client.request(m.code, "slow", "go", "") {}
        m.until("the handler to start") { started.count == 0L }
        m.server.stop()
        m.server.node.close()
        m.serverOpen = false
        release.countDown()
        m.until("the report") { m.errors.isNotEmpty() }
        assertIs<IllegalStateException>(m.errors.single())
    }

    @Test
    fun aCallbackThatThrowsIsReportedAndThePumpContinues() {
        val m = mesh()
        m.server.on("echo") { HopReply(it.args) }
        m.client.request(m.code, "echo", "go", "") { error("callback bug") }
        m.until("the report") { m.errors.isNotEmpty() }
        assertEquals("next", m.call("echo", "next").getOrThrow().text)
    }

    @Test
    fun replyToAMessageSendsANewMessageToItsSender() {
        val m = mesh()
        m.client.node.publishPrekey()
        m.server.node.publishPrekey()
        val to = m.client.node.learnContactCode(m.code)!!
        m.server.node.learnContactCode(m.client.node.contactCode())
        m.run(30)
        assertNotNull(m.client.node.send(to, body = "hello".toByteArray()))
        var received: HopMessage? = null
        m.until("the message") { m.server.node.pollInbox { received = it }; received != null }
        assertNotNull(m.server.node.reply(received!!, "re: hello"))
        var answer: HopMessage? = null
        m.until("the answer") { m.client.node.pollInbox { answer = it }; answer != null }
        assertEquals("re: hello", String(answer!!.body))
        assertContentEquals(m.server.node.address(), answer!!.from)
    }

    @Test
    fun thePartsDeskExamplePrintsItsTwoLines() {
        assumeLibhop()
        val lines = ArrayList<String>()
        partsDesk { lines.add(it) }
        assertEquals(listOf("201 reserved 2 x belt-a42, 3 left", "409 only 3 left"), lines)
    }
}
