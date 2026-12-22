package sh.hopme.bearers.meshtastic

/** Serializes radio operations. All methods must run on the port's serial executor. */
internal interface MeshRadioPort {
    fun write(bytes: ByteArray): Boolean
    fun read(): Boolean
    fun schedule(delayMs: Long, action: () -> Unit)
    fun received(bytes: ByteArray)
    fun configured() {}
    fun failed()
}

internal class MeshRadioSession(private val port: MeshRadioPort) {
    private data class Write(val bytes: ByteArray, val config: Boolean)
    private val writes = ArrayDeque<Write>()
    private var operation: String? = null
    private var pendingRead = false
    private var configured = false
    private var configWritten = false
    private var writingConfig = false
    private var configNonce = 0L
    private var reads = 0
    private var queueFree = true
    private var backpressureGeneration = 0
    private var active = true
    private var dispatching = false

    fun send(bytes: ByteArray, nonce: Long? = null) {
        if (!active) return
        if (nonce != null) {
            configNonce = nonce
            writes.addFirst(Write(bytes, true))
        } else {
            writes.addLast(Write(bytes, false))
        }
        pump()
    }

    fun notification() {
        if (!active || !configWritten) return
        pendingRead = true
        pump()
    }

    fun written(success: Boolean) {
        if (!active || operation != "write") return
        operation = null
        if (!success) return fail()
        if (writingConfig) configWritten = true
        pendingRead = true
        pump()
    }

    fun readComplete(bytes: ByteArray?, success: Boolean) {
        if (!active || operation != "read") return
        operation = null
        if (!success || bytes == null) return fail()
        if (bytes.isEmpty()) {
            reads = 0
        } else {
            if (++reads > if (configured) 64 else 1024) return fail()
            pendingRead = true
            dispatching = true
            when (val value = MeshtasticProto.decodeFromRadio(bytes)) {
                is MeshInbound.ConfigComplete -> if (value.nonce == configNonce) {
                    configured = true
                    reads = 0
                    port.configured()
                }
                is MeshInbound.QueueStatus -> {
                    queueFree = value.free > 0
                    val generation = ++backpressureGeneration
                    if (!queueFree) port.schedule(10_000) {
                        if (active && generation == backpressureGeneration) {
                            queueFree = true
                            pump()
                        }
                    }
                }
                else -> Unit
            }
            port.received(bytes)
            dispatching = false
        }
        pump()
    }

    fun close() {
        active = false
        writes.clear()
        operation = null
        pendingRead = false
        backpressureGeneration++
    }

    private fun fail() {
        close()
        port.failed()
    }

    private fun pump() {
        if (!active || operation != null || dispatching) return
        if (configWritten && pendingRead) {
            pendingRead = false
            operation = "read"
            if (!port.read()) fail()
            return
        }
        val next = writes.firstOrNull() ?: return
        if (!next.config && (!configWritten || !queueFree)) return
        writes.removeFirst()
        writingConfig = next.config
        operation = "write"
        if (!port.write(next.bytes)) fail()
    }
}
