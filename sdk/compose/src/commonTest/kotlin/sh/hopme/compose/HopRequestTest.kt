package sh.hopme.compose

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs

@OptIn(ExperimentalCoroutinesApi::class)
class HopRequestTest {
    private val code = "hop2:desk"
    private val engine = FakeHopEngine()
    private val peer = HopAddress.of(ByteArray(32) { 9 })

    private fun TestScope.client(engine: HopEngine = this@HopRequestTest.engine) = HopClient(engine, this)

    @Test
    fun aReplyArrivesForAContactCode() = runTest {
        val client = client()
        val reply = async { client.request(code, "time", "now", "x") }
        runCurrent()
        engine.respond(engine.requests.single().id, 201, "ok")
        client.runTick(1)

        assertEquals(201, reply.await().status)
        assertEquals("ok", reply.await().text)
        assertEquals(listOf(code), engine.learned)
        assertContentEquals("x".encodeToByteArray(), engine.requests.single().args)
        assertEquals(0, engine.responses.size)
    }

    @Test
    fun aRequestBeforeTheFirstLoopTickStillGivesTheNodeAClock() = runTest {
        val client = HopClient(engine, this, clock = { 42L })
        val call = launch { client.request(peer, "s", "m") }
        runCurrent()
        assertEquals(42L, engine.lastTickMs)
        call.cancelAndJoin()
    }

    @Test
    fun anErrorStatusIsAReplyNotAnException() = runTest {
        val client = client()
        for (status in listOf(404, 500)) {
            val reply = async { client.request(code, "nope", "x") }
            runCurrent()
            engine.respond(engine.requests.last().id, status, "no such service")
            client.runTick(1)
            assertEquals(status, reply.await().status)
        }
    }

    @Test
    fun aTimeoutNamesTheRequestAndTheLateReplyIsDropped() = runTest {
        val client = client()
        val failure = assertFailsWith<HopTimeoutException> { client.request(peer, "slow", "x", timeoutMs = 1_000) }
        val id = engine.requests.single().id
        assertContentEquals(id, failure.requestId)

        engine.respond(id, 200, "late")
        val strangers = ByteArray(32) { 7 }
        engine.respond(strangers, 200, "from before a restart")
        client.runTick(1)

        // Only our own late reply is consumed; the unknown one stays queued for whoever can read it.
        assertContentEquals(strangers, engine.responses.single().forRequestId)
    }

    @Test
    fun aCancelledCallAlsoDropsItsReply() = runTest {
        val client = client()
        val call = launch { client.request(peer, "slow", "x") }
        runCurrent()
        call.cancelAndJoin()
        engine.respond(engine.requests.single().id, 200, "late")
        client.runTick(1)
        assertEquals(0, engine.responses.size)
    }

    @Test
    fun theResponseQueueIsLeftAloneWithoutRequests() = runTest {
        engine.respond(ByteArray(32) { 7 }, 200, "someone else's")
        client().runTick(0)
        assertEquals(0, engine.responsePolls)
    }

    @Test
    fun anUnreadableDestinationFailsAtOnce() = runTest {
        val client = client()
        assertFailsWith<HopRequestException> { client.request("hop9:bad", "s", "m") }
        assertFailsWith<HopRequestException> { client.request("not-base58", "s", "m") }
        assertEquals(0, engine.requests.size)
    }

    @Test
    fun stoppingFailsWaitingAndLaterCalls() = runTest {
        val client = client()
        val waiting = async { runCatching { client.request(peer, "slow", "x") } }
        runCurrent()
        client.stop()
        assertIs<HopRequestException>(waiting.await().exceptionOrNull())
        assertFailsWith<HopRequestException> { client.request(peer, "slow", "x") }
        assertIs<HopSendResult.Rejected>(client.sendText(peer, "after close"))
        assertEquals(1, engine.requests.size)
    }

    @Test
    fun replyIsANewMessageToTheSender() = runTest {
        val client = client()
        engine.deliver(from = peer, body = "hello".encodeToByteArray())
        client.runTick(1)
        val message = client.state.value.allMessages().single()

        assertIs<HopSendResult.Accepted>(client.reply(message, "re: hello"))
        assertIs<HopSendResult.Accepted>(client.reply(message, byteArrayOf(1), "application/octet-stream"))

        assertEquals(listOf(peer, peer), engine.sent.map { it.to })
        assertContentEquals("re: hello".encodeToByteArray(), engine.sent.first().body)
    }

    // An engine written before requests existed: only the original members.
    private class OldEngine(private val inner: FakeHopEngine) : HopEngine {
        override fun address() = inner.address()
        override fun base58(address: HopAddress) = inner.base58(address)
        override fun addressFromBase58(text: String) = inner.addressFromBase58(text)
        override fun tick(nowMs: Long) = inner.tick(nowMs)
        override fun publishPrekey() = inner.publishPrekey()
        override fun setName(name: String) = inner.setName(name)
        override fun isSecured(peer: HopAddress) = inner.isSecured(peer)
        override fun send(to: HopAddress, contentType: String, body: ByteArray, requestAck: Boolean) =
            inner.send(to, contentType, body, requestAck)
        override fun pollInbox(onMessage: (EngineMessage) -> Boolean) = inner.pollInbox(onMessage)
        override fun statusOf(id: ByteArray) = inner.statusOf(id)
        override fun close() = inner.close()
    }

    @Test
    fun anOlderEngineStillRunsAndRefusesRequests() = runTest {
        val client = client(OldEngine(engine))
        client.runTick(0)
        assertFailsWith<HopRequestException> { client.request(peer, "s", "m") }
    }
}
