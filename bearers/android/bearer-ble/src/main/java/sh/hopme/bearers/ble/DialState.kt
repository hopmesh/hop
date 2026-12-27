package sh.hopme.bearers.ble

import sh.hopme.toHex

// Central owns synchronization for all access to this state.
internal class DialState(
    private val maxDials: Int = MAX_DIALS,
    private val lostMs: Long = LOST_MS,
    private val backoffFor: (Int, Long) -> Long = ::nextBackoffMs,
) {
    private data class Visit(
        var time: Long = Long.MIN_VALUE,
        var start: Int = 0,
        var count: Int = 0,
        var next: Int = 0,
        val peers: MutableMap<String, ByteArray> = linkedMapOf(),
    )

    private val inFlight = mutableSetOf<String>()
    private val backoff = mutableMapOf<String, Long>()
    private val failCount = mutableMapOf<String, Int>()
    private val addrToBkey = mutableMapOf<String, String>()
    private val visits = mutableMapOf<String, Visit>()
    private val awaitingHello = mutableSetOf<String>()
    private val pendingWaits = mutableSetOf<String>()
    private val pendingServiceChanges = linkedSetOf<String>()

    private fun peerKey(peer: ByteArray) = peer.copyOfRange(0, 6).toHex()
    private fun peerBackoffKey(key: String) = "peer:$key"

    fun tryClaim(addr: String, bkey: String, now: Long, haveLinkTo: (ByteArray) -> Boolean): Boolean {
        if (inFlight.size >= maxDials || addr in inFlight || now < (backoff[bkey] ?: 0L)) return false
        val visit = visits[addr]
        if (bkey == addr && visit != null && visit.time != Long.MIN_VALUE &&
            now - visit.time < BACKOFF_QUARANTINE_MS && visit.peers.isNotEmpty() &&
            visit.peers.all { (key, peer) ->
                haveLinkTo(peer) || key in awaitingHello || now < (backoff[peerBackoffKey(peerKey(peer))] ?: 0L)
            }) return false
        if (bkey != addr && visit?.peers?.values?.any { peerKey(it) == bkey && haveLinkTo(it) } == true) return false
        addrToBkey[addr] = bkey
        visits[addr]?.peers?.clear()
        inFlight += addr
        return true
    }

    fun queueServiceChange(addr: String) { pendingServiceChanges += addr }
    fun hasServiceChange(addr: String): Boolean = addr in pendingServiceChanges
    fun pendingServiceChanges(): List<String> = pendingServiceChanges.toList()
    fun clearServiceChange(addr: String) { pendingServiceChanges -= addr }

    fun claimServiceChange(addr: String): Boolean {
        if (inFlight.size >= maxDials || addr in inFlight) return false
        addrToBkey[addr] = addr
        visits[addr]?.peers?.clear()
        inFlight += addr
        return true
    }

    fun instances(addr: String, count: Int): Int {
        val v = visits.getOrPut(addr) { Visit() }
        v.peers.clear()
        v.count = count.coerceIn(0, 8)
        v.next = 0
        return v.count
    }

    fun nextInstance(addr: String): Int? {
        val v = visits[addr] ?: return null
        if (v.next >= v.count) return null
        return (v.start + v.next++) % v.count
    }

    fun promote(addr: String, peerId: ByteArray) {
        visits.getOrPut(addr) { Visit() }.peers[peerId.toHex()] = peerId.copyOf()
    }

    fun readPeer(addr: String, peerId: ByteArray, now: Long, linked: (ByteArray) -> Boolean): Boolean {
        val v = visits.getOrPut(addr) { Visit() }
        val key = peerId.toHex()
        val backoffKey = peerBackoffKey(peerKey(peerId))
        val duplicate = key in v.peers
        promote(addr, peerId)
        if (linked(peerId)) { clear(backoffKey); return false }
        if (duplicate || key in awaitingHello || now < (backoff[backoffKey] ?: 0L)) return false
        awaitingHello += key
        return true
    }

    fun endVisit(addr: String, now: Long, aborted: Boolean, jitter: Long) {
        val v = visits.getOrPut(addr) { Visit() }
        v.time = now
        if (aborted && v.count > 0) v.start = (v.start + 1) % v.count
        val key = bkeyOf(addr)
        if ((key == addr && v.peers.isNotEmpty()) || (key != addr && v.peers.values.any { peerKey(it) == key })) clear(key)
        else charge(key, now, jitter)
        inFlight -= addr
    }

    fun peerUp(peerId: ByteArray) {
        awaitingHello -= peerId.toHex()
        clear(peerBackoffKey(peerKey(peerId)))
    }
    fun peerFailed(peerId: ByteArray, now: Long, jitter: Long) {
        awaitingHello -= peerId.toHex()
        charge(peerBackoffKey(peerKey(peerId)), now, jitter)
    }
    fun peerCancelled(peerId: ByteArray) { awaitingHello -= peerId.toHex() }
    fun peerIdFor(addr: String): ByteArray? = visits[addr]?.peers?.values?.lastOrNull()
    fun hasVisited(addr: String): Boolean = visits[addr]?.time != null && visits[addr]?.time != Long.MIN_VALUE
    fun bkeyOf(addr: String): String = addrToBkey[addr] ?: addr
    fun release(addr: String) { inFlight -= addr }
    fun fail(addr: String, now: Long, jitter: Long) { inFlight -= addr; charge(bkeyOf(addr), now, jitter) }
    fun succeededForAddr(addr: String) = clear(bkeyOf(addr))
    fun succeededForAddr(peerId: ByteArray) = peerUp(peerId)
    fun clearBackoffForAddr(addr: String) { backoff.remove(bkeyOf(addr)) }
    fun addWait(addr: String): Boolean = pendingWaits.add(addr)
    fun removeWait(addr: String) { pendingWaits.remove(addr) }
    fun clearInFlight() { inFlight.clear(); awaitingHello.clear(); pendingServiceChanges.clear() }

    private fun clear(key: String) { failCount.remove(key); backoff.remove(key) }
    private fun charge(key: String, now: Long, jitter: Long) {
        val n = (failCount[key] ?: 0) + 1
        failCount[key] = n
        backoff[key] = now + backoffFor(n, jitter)
        backoff.entries.removeAll { it.value < now - lostMs }
        failCount.keys.retainAll(backoff.keys)
    }

    fun inFlightCount(): Int = inFlight.size
    fun inFlightContains(addr: String): Boolean = addr in inFlight
    fun backoffUntil(bkey: String): Long? = backoff[bkey]
    fun failCountOf(bkey: String): Int = failCount[bkey] ?: 0
    fun isWaiting(addr: String): Boolean = addr in pendingWaits
}
