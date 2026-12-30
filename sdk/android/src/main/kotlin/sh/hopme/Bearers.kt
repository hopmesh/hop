// Bearers, the Kotlin transport kit, shipped WITH the Hop SDK (parity with the Swift Bearers.swift)
// so an Android bearer module depends on nothing but this SDK. Defines the in-process bearer contract
// (Bearer/LinkSink), the registry/multiplexer (BearerManager, one global LinkId space), and the
// runtime that binds them to a HopNode (the C ABI). Pure Kotlin, no Android types, an Android
// transport (BLE/LAN/Wi-Fi Direct/Relay) lives in its own module and only implements `Bearer`.

package sh.hopme

/** A transport link identifier, unique per (re)connection within a Bearer (the Swift SDK: `UInt64`). */
typealias LinkId = Long

/** What a Bearer reports to the BearerManager. The only seam between a transport and the node mux. */
interface LinkSink {
    fun linkUp(link: Long, role: HopRole, peerId: ByteArray)
    fun linkBytes(link: Long, bytes: ByteArray)
    fun linkDown(link: Long)
}

/** A transport that forms links and shuttles bytes. Implement in a bearer module, register with a
 *  BearerManager. The bearer owns liveness + one-pipe-per-peer dedup; the consumer sees up/bytes/down. */
interface Bearer {
    var sink: LinkSink?
    val transportName: String      // short UI tag ("BT"/"LAN"/"P2P"/"Relay")
    val relayScope: String? get() = null
    val preauthDeadlineMs: Long get() = 10_000L
    fun start()
    fun stop()
    fun send(bytes: ByteArray, link: Long)
    fun close(link: Long) {}
    fun authenticated(link: Long) {}
}

/** Registry + multiplexer. Mints a process-global LinkId per link and translates each bearer's local
 *  id into it, so the consumer keys all state on ONE id space regardless of radio. */
class BearerManager(baseLinkId: Long = 1, private val clockMs: () -> Long = System::currentTimeMillis) : Bearer {
    override var sink: LinkSink? = null
    override val transportName = "Mesh"

    private val lock = Any()
    private val reconcileLock = Any()
    private val bearers = ArrayList<Bearer>()
    private val lanes = ArrayList<Lane>()
    private var nextGlobal = baseLinkId
    private val toGlobal = HashMap<Bearer, HashMap<Long, Long>>()
    private val fromGlobal = HashMap<Long, Pair<Bearer, Long>>()
    private val pendingLinks = HashMap<Long, Pair<Bearer, Long>>()
    private val pendingOpenedMs = HashMap<Long, Long>()
    private val securedLinks = HashSet<Long>()
    /** Enablement keyed by [Bearer.transportName], NOT by bearer object. ABSENT MEANS ENABLED.
     *
     *  The name is the key because the guarantee is stated per name ("no bearer carrying that
     *  transportName may surface a new linkUp"), and setEnabled/isEnabled/bearerStates are all addressed
     *  by name. Keyed by object identity instead, a bearer registered AFTER its tag was disabled carried
     *  no entry, so [start] started it, [up] accepted its links, and [bearerStates] flipped the tag back
     *  to true because it ORed over the group: a disabled transport silently live again, with the UI
     *  agreeing it was on. */
    private val disabledNames = HashSet<String>()
    /** PLAT-001: bearers whose [Bearer.stop] has returned and which have not been started since.
     *  ABSENT MEANS NOT STOPPED, so a bearer never driven through start/stop behaves as before. This
     *  is the manager's half of the enablement guarantee: enablement used to be enforced only when
     *  the manager called INTO a bearer (start/stop) and never when a bearer called BACK, so a link
     *  that finished its handshake after stop() re-registered a transport the user had switched off. */
    private val stoppedBearers = java.util.Collections.newSetFromMap(java.util.IdentityHashMap<Bearer, Boolean>())
    private var started = false

    /** Register a bearer. If its [Bearer.transportName] is currently DISABLED it registers dormant:
     *  [start] skips it and [up] refuses its links until the tag is enabled. Registering into a disabled
     *  tag used to be the hole in the per-name guarantee (see [disabledNames]). */
    fun register(bearer: Bearer) {
        val lane = Lane(this, bearer)
        bearer.sink = lane
        synchronized(lock) { lanes.add(lane); bearers.add(bearer) }
    }

    // Per-transport enablement -------------------------------------------------------------------
    //
    // Not every integrator wants every radio. A product may ship BLE-only, or let the user turn the
    // relay off to keep traffic off the internet, and that has to be revocable at RUNTIME: deciding
    // at registration time would mean an app restart to change your mind.
    //
    // `transportName` is the handle, because it is the identity the consumer already sees (the
    // per-peer `xport=` tag, `transportNameOf`) and the only bearer property meaningful outside this
    // file. That promotes it from "cosmetic" to an identifier, so two bearers sharing a name are one
    // addressable group and `setEnabled` applies to all of them rather than picking one arbitrarily.

    /** Enable/disable the transport [transportName], covering EVERY bearer registered under that name
     *  now or later; returns whether any bearer currently matched. Idempotent.
     *
     *  Disabling calls each matching bearer's [Bearer.stop] and tears down its live links. Stopping alone
     *  would leave the consumer holding links that can never carry bytes again, which is worse than a
     *  closed link: the node would keep choosing a dead path instead of re-offering over another one.
     *  Enabling starts them if the manager is started, otherwise they go live on the next [start].
     *
     *  GUARANTEED THE MOMENT THIS RETURNS, for `enabled == false`: no bearer under this name can surface
     *  a new link to the consumer ([up] refuses it, so no global id is minted and nothing reaches
     *  fromGlobal, [send] or [activeTransports]), including a link that was mid-handshake when the toggle
     *  landed and including a bearer registered under the name afterwards.
     *
     *  NOT GUARANTEED: that the radio is off. [Bearer.stop] is PERMITTED to finish its hardware teardown
     *  asynchronously, in which case the transport can still be advertising or scanning after this
     *  returns (it cannot form a usable link while doing so). The Android BLE bearer's own teardown IS
     *  synchronous, stopScan / stopAdvertisingSet / GATT close all run inside its stop(); the APPLE BLE
     *  bearer defers its CoreBluetooth teardown to bleQueue, so the two platforms differ here and this
     *  contract is deliberately the weaker of the two. A host needing true radio silence as a
     *  postcondition must get it from the bearer, not here. */
    fun setEnabled(transportName: String, enabled: Boolean): Boolean {
        val toStart = ArrayList<Bearer>(); val toStop = ArrayList<Bearer>()
        val matched: Boolean
        synchronized(lock) {
            val matches = bearers.filter { it.transportName == transportName }
            matched = matches.isNotEmpty()
            val wasEnabled = !disabledNames.contains(transportName)
            if (wasEnabled != enabled) {                     // idempotent
                if (enabled) { disabledNames.remove(transportName); if (started) toStart.addAll(matches) }
                else { disabledNames.add(transportName); toStop.addAll(matches) }
            }
        }
        // Outside the lock: a bearer's start/stop touches radios and can block.
        toStop.forEach { stopAndTearDown(it) }
        toStart.forEach { doStart(it) }
        return matched
    }

    /** Is this transport enabled? False for a name no bearer is registered under. */
    fun isEnabled(transportName: String): Boolean = synchronized(lock) {
        bearers.any { it.transportName == transportName } && !disabledNames.contains(transportName)
    }

    /** Every registered transport name mapped to its enablement, for a settings UI. One entry per NAME,
     *  which is the unit enablement is keyed by, so two bearers sharing a name cannot disagree. */
    fun bearerStates(): Map<String, Boolean> = synchronized(lock) {
        val out = LinkedHashMap<String, Boolean>()
        for (b in bearers) out[b.transportName] = !disabledNames.contains(b.transportName)
        out
    }

    /** Stop a bearer and synthesize `linkDown` for every link it still owned, so the consumer's link
     *  table cannot outlive the transport carrying it. */
    private fun stopAndTearDown(bearer: Bearer) {
        doStop(bearer)
        val orphans = synchronized(lock) {
            val gs = toGlobal.remove(bearer)?.values?.sorted() ?: emptyList()
            gs.forEach {
                fromGlobal.remove(it)
                pendingLinks.remove(it)
                pendingOpenedMs.remove(it)
                securedLinks.remove(it)
            }
            gs
        }
        orphans.forEach { sink?.linkDown(it) }
    }

    /** Start only the ENABLED bearers. A disabled transport must stay down across a stop/start cycle,
     *  or the setting silently reverts the next time the host restarts the mesh. */
    override fun start() {
        val live = synchronized(lock) { started = true; bearers.filter { !disabledNames.contains(it.transportName) } }
        live.forEach { doStart(it) }
    }

    /** Stop everything, including disabled bearers (already stopped, and per-bearer stop is
     *  idempotent). Enablement is preserved so a later [start] honours it. */
    override fun stop() {
        synchronized(lock) { started = false }
        snapshot().forEach { doStop(it) }
    }

    // F-10: isolate each bearer's start/stop so one throwing (e.g. BLE listen failing when Bluetooth
    // is off at launch) can't abort the others (LAN + relay) or crash the caller's thread. These are
    // also where the manager records whether a bearer is currently meant to be running.
    private fun doStart(b: Bearer) {
        synchronized(lock) { stoppedBearers.remove(b) }
        try { b.start() } catch (e: Throwable) { System.err.println("bearer start failed: ${e.message}") }
    }
    private fun doStop(b: Bearer) {
        // Mark BEFORE the call: a bearer can surface a link from another thread while its own stop()
        // is still tearing radios down, and that link must not reach the consumer either.
        synchronized(lock) { stoppedBearers.add(b) }
        try { b.stop() } catch (e: Throwable) { System.err.println("bearer stop failed: ${e.message}") }
    }

    /** PLAT-001: may a link from this bearer reach the consumer right now? False once its TRANSPORT is
     *  disabled (per name, so this holds for a bearer registered after the toggle too) or this bearer
     *  itself has been stopped and not restarted. Callers hold [lock]. */
    private fun acceptsLinks(bearer: Bearer): Boolean =
        !disabledNames.contains(bearer.transportName) && !stoppedBearers.contains(bearer)

    override fun send(bytes: ByteArray, link: Long) {
        val route = synchronized(lock) { fromGlobal[link] } ?: return
        route.first.send(bytes, route.second)
    }

    private fun snapshot(): List<Bearer> = synchronized(lock) { ArrayList(bearers) }

    fun transportNameOf(link: LinkId): String? = synchronized(lock) { fromGlobal[link] }?.first?.transportName
    fun relayScopeOf(link: LinkId): String? = synchronized(lock) { fromGlobal[link] }?.first?.relayScope

    /** Live link count per transport name (the twin of Swift's `activeTransports()`). Counts the
     *  MANAGER's links, so it includes a transport-level link the node has not yet handshaked. */
    fun activeTransports(): Map<String, Int> = synchronized(lock) {
        val out = HashMap<String, Int>()
        for ((bearer, _) in fromGlobal.values) out[bearer.transportName] = (out[bearer.transportName] ?: 0) + 1
        out
    }

    /** Counts links confirmed up as of the last tick (reconciliation). */
    fun securedTransports(): Map<String, Int> {
        val routes = synchronized(lock) { fromGlobal.filterKeys { securedLinks.contains(it) }.values.toList() }
        val out = HashMap<String, Int>()
        for ((bearer, _) in routes) {
            val name = bearer.transportName
            out[name] = (out[name] ?: 0) + 1
        }
        return out
    }

    fun markSecured(globalLinkId: Long) {
        val route = synchronized(lock) {
            pendingOpenedMs.remove(globalLinkId)
            pendingLinks.remove(globalLinkId)
        }
        route?.let { (bearer, local) -> bearer.authenticated(local) }
    }

    /** Serialize passes; secured state reflects the last tick (reconciliation). The node runs outside the manager lock. */
    fun reconcile(isUp: (Long) -> Boolean) = synchronized(reconcileLock) {
        val links = synchronized(lock) { fromGlobal.keys.toList() }
        for (id in links) {
            val up = isUp(id)
            var authenticated: Pair<Bearer, Long>? = null
            var closed: Pair<Bearer, Long>? = null
            synchronized(lock) {
                val route = fromGlobal[id]
                if (route != null) {
                    if (up && securedLinks.add(id)) {
                        authenticated = pendingLinks.remove(id)
                        pendingOpenedMs.remove(id)
                    } else if (!up && securedLinks.contains(id)) {
                        closed = removeLinkLocked(id)
                    }
                }
            }
            authenticated?.let { (bearer, local) -> bearer.authenticated(local) }
            closed?.let { (bearer, local) -> bearer.close(local); sink?.linkDown(id) }
        }
    }

    private fun removeLinkLocked(id: Long): Pair<Bearer, Long>? {
        val route = fromGlobal.remove(id) ?: return null
        toGlobal[route.first]?.remove(route.second)
        pendingLinks.remove(id)
        pendingOpenedMs.remove(id)
        securedLinks.remove(id)
        return route
    }

    fun checkPreauthDeadlines(nowMs: Long = System.currentTimeMillis(), deadlineMs: Long? = null) {
        val pending = synchronized(lock) {
            pendingOpenedMs.mapNotNull { (id, opened) -> pendingLinks[id]?.first?.let { Triple(id, opened, it) } }
        }
        for ((id, opened, bearer) in pending) {
            val limit = deadlineMs ?: bearer.preauthDeadlineMs
            if (nowMs < opened || nowMs - opened < limit) continue
            val route = synchronized(lock) {
                if (pendingOpenedMs[id] == opened && pendingLinks[id]?.first === bearer) removeLinkLocked(id) else null
            } ?: continue
            try { route.first.close(route.second) }
            catch (e: Throwable) { System.err.println("bearer close failed: ${e.message}") }
            try { sink?.linkDown(id) }
            catch (e: Throwable) { System.err.println("link down failed: ${e.message}") }
        }
    }

    internal fun up(bearer: Bearer, local: Long, role: HopRole, peerId: ByteArray) {
        val g: Long
        val opened = clockMs()
        synchronized(lock) {
            // PLAT-001: a bearer that is disabled or stopped may still surface a link it had in
            // flight when the toggle landed (a BLE L2CAP channel that was open but had not yet
            // completed HELLO). Drop it here, the ONE choke point both platforms share: minting a
            // global id for it would put a "disabled" transport back into fromGlobal, make send()
            // route node packets over it, and make activeTransports() disagree with bearerStates().
            // The bearer's own stop() closes the pipe; this keeps the consumer from ever learning it.
            if (!acceptsLinks(bearer)) return
            g = nextGlobal++
            toGlobal.getOrPut(bearer) { HashMap() }[local] = g
            fromGlobal[g] = bearer to local
            pendingLinks[g] = bearer to local
            pendingOpenedMs[g] = opened
        }
        sink?.linkUp(g, role, peerId)
    }

    internal fun bytes(bearer: Bearer, local: Long, data: ByteArray) {
        val g = synchronized(lock) { toGlobal[bearer]?.get(local) } ?: return
        sink?.linkBytes(g, data)
    }

    internal fun down(bearer: Bearer, local: Long) {
        val g = synchronized(lock) {
            val g = toGlobal[bearer]?.get(local)
            if (g != null) {
                toGlobal[bearer]?.remove(local)
                fromGlobal.remove(g)
                pendingLinks.remove(g)
                pendingOpenedMs.remove(g)
                securedLinks.remove(g)
            }
            g
        } ?: return
        sink?.linkDown(g)
    }

    companion object {
        const val PREAUTH_DEADLINE_MS = 10_000L
    }
}

private class Lane(private val manager: BearerManager, private val bearer: Bearer) : LinkSink {
    override fun linkUp(link: Long, role: HopRole, peerId: ByteArray) = manager.up(bearer, link, role, peerId)
    override fun linkBytes(link: Long, bytes: ByteArray) = manager.bytes(bearer, link, bytes)
    override fun linkDown(link: Long) = manager.down(bearer, link)
}

/** Ties a HopNode (C ABI) to a BearerManager: bearer links drive the node's seam; pump() drains the
 *  node's outbound packets back to the owning bearer.
 *
 *  It also serves and calls hops:// for you: [on] answers requests and [request] sends them, both
 *  driven by [pump]. Handlers run on [handlerExecutor], by default one background thread. */
class HopRuntime(
    val node: HopNode,
    baseLinkId: Long = 1_000_000,
    private val clockMs: () -> Long = System::currentTimeMillis,
    handlerExecutor: java.util.concurrent.Executor = serialHandlerExecutor(),
) {
    val bearers = BearerManager(baseLinkId, clockMs)
    private val requests = Requests(node, clockMs, handlerExecutor)

    /** libhop refuses a request until its clock has been set once. */
    private var clockSet = false

    /** Where failures that no caller can see are reported: a handler or callback that threw, or a
     *  reply that could not be sent. Prints the stack trace by default. */
    var onError: (Throwable) -> Unit
        get() = requests.onError
        set(value) { requests.onError = value }

    init {
        bearers.sink = object : LinkSink {
            override fun linkUp(link: Long, role: HopRole, peerId: ByteArray) {
                val relay = bearers.relayScopeOf(link)
                if (relay != null) node.linkUpPrivate(link, relay) else node.linkUp(link, role)
            }
            override fun linkBytes(link: Long, bytes: ByteArray) = node.bytesReceived(link, bytes)
            override fun linkDown(link: Long) = node.linkDown(link)
        }
    }

    fun register(bearer: Bearer) = bearers.register(bearer)
    fun start() = bearers.start()
    fun stop() = bearers.stop()
    fun pump() {
        requests.dispatch()
        node.drainOutgoing { link, bytes -> bearers.send(bytes, link) }
    }

    /** Answer requests for [service] with what [handler] returns; null is 204 with an empty body.
     *
     *  The handler runs off the pump, once per request while it is in progress, so it may block and
     *  may call [request]. One that throws gets three attempts and then the caller gets 500. Delivery
     *  is at least once: after a restart, a request that was not yet answered arrives again.
     *
     *  Once any handler is registered, a request for a service with none is answered 404 after two
     *  seconds. */
    fun on(service: String, handler: (HopServiceRequest) -> HopReply?) = requests.on(service, handler)

    /** Send a request to [to], a contact code or base58 address, and get the reply in [callback].
     *
     *  A reply of any status, 404 and 500 included, is a success. No reply within [timeoutMs] is a
     *  [HopTimeoutException], and the request is still on its way. [callback] runs once, inside
     *  [pump]. Returns the request id.
     *
     *  Throws, having sent nothing, for an address this node does not know
     *  ([UnknownIdentity], [IllegalArgumentException]) or a closed node ([IllegalStateException]). */
    fun request(
        to: String,
        service: String,
        method: String,
        body: ByteArray,
        timeoutMs: Long = 15_000,
        callback: (Result<HopReply>) -> Unit,
    ): ByteArray = request(requests.address(to), service, method, body, timeoutMs, callback)

    /** [request] with a text body. */
    fun request(
        to: String,
        service: String,
        method: String,
        body: String,
        timeoutMs: Long = 15_000,
        callback: (Result<HopReply>) -> Unit,
    ): ByteArray = request(to, service, method, body.toByteArray(Charsets.UTF_8), timeoutMs, callback)

    /** [request] to a 32-byte address. */
    fun request(
        to: ByteArray,
        service: String,
        method: String,
        body: ByteArray,
        timeoutMs: Long = 15_000,
        callback: (Result<HopReply>) -> Unit,
    ): ByteArray {
        if (!clockSet) {
            node.tick(clockMs())
            clockSet = true
        }
        return requests.request(to, service, method, body, timeoutMs, callback)
    }

    fun tick(nowMs: Long) {
        clockSet = true
        node.tick(nowMs)
        bearers.reconcile { node.isLinkUp(it) }
        bearers.checkPreauthDeadlines(nowMs)
    }
}
