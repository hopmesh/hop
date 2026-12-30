// hops:// the easy way: answer a request by returning a value, and call one with the contact code you
// were given. Everything here sits on the HopNode calls in Hop.kt and is driven by HopRuntime.pump(),
// so a host that polls and replies by hand keeps working as long as it never calls `on`.

package sh.hopme

import java.nio.ByteBuffer
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executor
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/** The answer to an hops:// request: what a handler returns and what [HopRuntime.request] delivers.
 *  A body on its own is status 200. */
data class HopReply(val status: Int, val body: ByteArray) {
    constructor(status: Int, body: String) : this(status, body.toByteArray(Charsets.UTF_8))
    constructor(body: ByteArray) : this(200, body)
    constructor(body: String) : this(200, body)

    init {
        require(status in 0..0xffff) { "Hop reply status must fit 16 bits, got $status" }
    }

    /** The body as UTF-8 text. */
    val text: String get() = body.toString(Charsets.UTF_8)

    override fun equals(other: Any?): Boolean =
        this === other || (other is HopReply && status == other.status && body.contentEquals(other.body))

    override fun hashCode(): Int = 31 * status + body.contentHashCode()
}

/** No reply arrived before the timeout. The request is NOT cancelled: it is stored and forwarded, so
 *  the other side can still receive and answer it. [requestId] is the id [HopRuntime.request]
 *  returned. */
class HopTimeoutException(val requestId: ByteArray) :
    Exception("No reply before the timeout. The request is still on its way.")

private const val HANDLER_ATTEMPTS = 3
private const val RETRY_DELAY_MS = 1_000L
private const val UNKNOWN_SERVICE_MS = 2_000L

/** One daemon thread: handlers stay serial, run off the pump, and the thread exits when idle. */
internal fun serialHandlerExecutor(): Executor =
    ThreadPoolExecutor(1, 1, 30, TimeUnit.SECONDS, LinkedBlockingQueue()) { task ->
        Thread(task, "hop-handlers").apply { isDaemon = true }
    }.apply { allowCoreThreadTimeOut(true) }

/** The request and reply bookkeeping behind [HopRuntime.on] and [HopRuntime.request].
 *
 *  A HopNode poll holds the node's lock until it returns, so the poll callbacks here only sort items:
 *  handlers, replies and caller callbacks all run afterwards. That same lock is what keeps a queued
 *  request from reaching a handler twice, because a reply is sent under it too. */
internal class Requests(
    private val node: HopNode,
    private val clockMs: () -> Long,
    private val executor: Executor,
) {
    /** A queued request this process has seen. */
    private class Inbound(val firstSeen: Long) {
        /** A handler (or a 404) has it, or it could not be removed: not dispatched again. */
        @Volatile var busy = false
        @Volatile var retryAt = 0L
        var failures = 0
    }

    private class Waiting(val since: Long, val timeoutMs: Long, val callback: (Result<HopReply>) -> Unit)

    @Volatile var onError: (Throwable) -> Unit = { it.printStackTrace() }

    private val handlers = ConcurrentHashMap<String, (HopServiceRequest) -> HopReply?>()
    private val inbound = ConcurrentHashMap<ByteBuffer, Inbound>()
    private val waiting = ConcurrentHashMap<ByteBuffer, Waiting>()

    /** Ids this process timed out on: a late reply is accepted and dropped to free its queue slot. */
    private val abandoned: MutableSet<ByteBuffer> =
        Collections.newSetFromMap(ConcurrentHashMap<ByteBuffer, Boolean>())

    fun on(service: String, handler: (HopServiceRequest) -> HopReply?) {
        handlers[service] = handler
    }

    /** The destination address for a contact code (which contains `:`) or a base58 address. */
    fun address(destination: String): ByteArray =
        if (':' in destination) {
            requireNotNull(node.learnContactCode(destination)) { "Not a valid Hop contact code." }
        } else {
            requireNotNull(HopAddress.fromBase58(destination)) { "Not a Hop address or contact code." }
        }

    fun request(
        to: ByteArray,
        service: String,
        method: String,
        body: ByteArray,
        timeoutMs: Long,
        callback: (Result<HopReply>) -> Unit,
    ): ByteArray {
        val id = send(to, service, method, body)
        await(id, timeoutMs, callback)
        return id
    }

    private fun send(to: ByteArray, service: String, method: String, body: ByteArray): ByteArray =
        checkNotNull(node.sendServiceRequestChecked(to, service, method, body)) { "libhop refused the request" }

    private fun await(id: ByteArray, timeoutMs: Long, callback: (Result<HopReply>) -> Unit) {
        waiting[ByteBuffer.wrap(id.copyOf())] = Waiting(clockMs(), timeoutMs, callback)
    }

    /** Called from [HopRuntime.pump]. Touches the request queue only once a handler is registered, and
     *  the response queue only while this process has requests of its own out. */
    fun dispatch() {
        if (handlers.isNotEmpty()) serve()
        if (waiting.isNotEmpty() || abandoned.isNotEmpty()) {
            collect()
            expire()
        }
    }

    // ---- caller side -----------------------------------------------------------------------------

    private fun collect() {
        val answered = ArrayList<Pair<Waiting, HopReply>>()
        node.pollServiceResponsesAccepting { take(it, answered) }
        for ((caller, reply) in answered) deliver(caller, Result.success(reply))
    }

    /** The one place a response is consumed. Returns whether to accept it: anything that is not ours
     *  belongs to a host that sends and polls by hand, and stays queued. */
    private fun take(response: HopServiceResponse, answered: MutableList<Pair<Waiting, HopReply>>): Boolean {
        val key = ByteBuffer.wrap(response.forRequestId)
        val caller = waiting.remove(key) ?: return abandoned.remove(key)
        answered.add(caller to HopReply(response.status, response.body))
        return true
    }

    private fun expire() {
        val now = clockMs()
        for ((key, caller) in waiting) {
            if (now - caller.since < caller.timeoutMs || waiting.remove(key) == null) continue
            abandoned.add(key)
            deliver(caller, Result.failure(HopTimeoutException(key.array().copyOf())))
        }
    }

    private fun deliver(caller: Waiting, result: Result<HopReply>) {
        try {
            caller.callback(result)
        } catch (t: Throwable) {
            onError(t)
        }
    }

    // ---- service side ----------------------------------------------------------------------------

    private fun serve() {
        val now = clockMs()
        val queued = HashSet<ByteBuffer>()
        val due = ArrayList<() -> Unit>()
        node.pollServiceRequestsAccepting { request ->
            val key = ByteBuffer.wrap(request.requestId)
            queued.add(key)
            val entry = inbound.getOrPut(key) { Inbound(now) }
            if (!entry.busy) {
                val handler = handlers[request.service]
                if (handler != null && now >= entry.retryAt) {
                    entry.busy = true
                    due.add { executor.execute { run(handler, request, key, entry) } }
                } else if (handler == null && now - entry.firstSeen >= UNKNOWN_SERVICE_MS) {
                    // The delay covers a handler registered just after a restart.
                    entry.busy = true
                    due.add { answer(request, key, HopReply(404, "no such service")) }
                }
            }
            false
        }
        // Forget requests that left the queue some other way (expired, or accepted by hand).
        val entries = inbound.entries.iterator()
        while (entries.hasNext()) {
            val (key, entry) = entries.next()
            if (!entry.busy && key !in queued) entries.remove()
        }
        for (task in due) task()
    }

    /** Runs a handler. A failure is tried at once, on the next pump, then after a second; then the
     *  caller gets 500. The exception stays here and never reaches the caller. */
    private fun run(
        handler: (HopServiceRequest) -> HopReply?,
        request: HopServiceRequest,
        key: ByteBuffer,
        entry: Inbound,
    ) {
        val reply = try {
            handler(request) ?: HopReply(204, ByteArray(0))
        } catch (t: Throwable) {
            onError(t)
            if (++entry.failures < HANDLER_ATTEMPTS) {
                entry.retryAt = if (entry.failures == 1) 0L else clockMs() + RETRY_DELAY_MS
                entry.busy = false
                return
            }
            HopReply(500, "the handler failed")
        }
        answer(request, key, reply)
    }

    /** Sending a response also accepts the request, which removes it from the queue. */
    private fun answer(request: HopServiceRequest, key: ByteBuffer, reply: HopReply) {
        fun send(value: HopReply): Boolean =
            node.sendServiceResponse(request.from, request.requestId, value.status, value.body)
        try {
            var removed = send(reply)
            if (!removed) {
                onError(IllegalStateException("libhop refused the ${reply.status} reply for ${request.service}"))
                // Never rerun the handler for this: answer 500, or failing that drop the request.
                removed = send(HopReply(500, "the handler failed")) || node.acceptServiceRequest(request.requestId)
            }
            if (removed) inbound.remove(key)
        } catch (closed: IllegalStateException) {
            onError(closed) // the node was closed while the handler ran
        }
    }
}
