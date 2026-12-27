package sh.hopme

import com.sun.jna.Callback
import com.sun.jna.CallbackReference
import com.sun.jna.NativeLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/**
 * #562: a node hands libhop the SAME callback object for a function on every call.
 *
 * JNA makes a native trampoline and a JNI global reference for each callback OBJECT it is given and
 * frees them only after that object is garbage collected. One object per call cost an Android host
 * its 51,200 global references in about forty minutes of draining and polling.
 */
class HopNodeCallbackReuseTest {

    /** How many callback objects JNA holds a native trampoline for right now.
     *
     *  Read from JNA's own table, because that table IS the resource that ran out. It is private to
     *  JNA: if an upgrade renames it this fails by name, and the count has to be found again. */
    private fun nativeCallbacks(): Int {
        val table = CallbackReference::class.java.getDeclaredField("callbackMap").apply { isAccessible = true }
        val guard = CallbackReference::class.java.getDeclaredField("pointerCallbackMap").apply { isAccessible = true }
        @Suppress("UNCHECKED_CAST")
        val held = table.get(null) as Map<Callback, *>
        return synchronized(guard.get(null)) { held.size }
    }

    @Test
    fun drainingAndPollingMakeNoNativeCallbackAfterTheFirstPass() {
        assumeLibhop()
        HopNode.ephemeral().use { a ->
            HopNode.ephemeral().use { b ->
                val loop = DirectLoopback(a, b)
                loop.handshake()
                assertNotNull(a.hpsRegister("lobby", HpsKind.CHANNEL, HpsAccess.OPEN, HpsVisibility.PRIVATE))
                val bAddr = b.address()
                val arrived = HashSet<String>()

                // Every function of a node that takes a callback, as a host's pump calls them.
                fun pass() {
                    a.drainOutgoing { _, bytes -> b.bytesReceived(1, bytes) }
                    b.drainOutgoing { _, bytes -> a.bytesReceived(1, bytes) }
                    loop.now += 100
                    a.tick(loop.now)
                    b.tick(loop.now)
                    b.pollInboxAccepting { message ->
                        arrived += String(message.body)
                        true
                    }
                    for (node in listOf(a, b)) {
                        node.pollInbox { }
                        node.pollServiceRequestsAccepting { false }
                        node.pollServiceResponses { }
                        node.pollHpsMessages { }
                        node.pollHpsInvites { }
                        node.hpsMyTopics()
                        node.hpsBrowse()
                        node.hpsPending("lobby")
                        node.hpsMembers("lobby")
                    }
                }

                // JNA makes a function's callback the first time the function is called.
                pass()
                a.hpsRekey("lobby")

                var held = nativeCallbacks()
                var sent = 0
                repeat(PASSES) { i ->
                    if (i % (PASSES / MESSAGES) == 0) {
                        assertNotNull(a.send(bAddr, body = "message $sent".toByteArray()))
                        sent += 1
                    }
                    pass()
                    if (i < REKEYS) a.hpsRekey("lobby")
                    val now = nativeCallbacks()
                    assertTrue(now <= held, "pass $i left ${now - held} native callback(s) behind")
                    held = now
                }

                // The callbacks that were reused are the ones that carried these.
                repeat(200) { pass() }
                assertEquals(MESSAGES, sent)
                assertEquals((0 until MESSAGES).map { "message $it" }.toSet(), arrived)
            }
        }
    }

    @Test
    fun aCallFromInsideASinkHasItsOwnTurnAndTheOuterOneResumes() {
        val standing = StandingDrainSink()
        val seen = ArrayList<String>()
        val none = NativeLong(0)

        standing.serving(DrainSink { _, link, _, _ ->
            seen += "outer $link"
            if (link == 1L) {
                standing.serving(DrainSink { _, inner, _, _ -> seen += "inner $inner" }) {
                    standing.invoke(null, 7, null, none)
                }
            }
        }) {
            standing.invoke(null, 1, null, none)
            standing.invoke(null, 2, null, none)
        }

        assertEquals(listOf("outer 1", "inner 7", "outer 2"), seen)
    }

    @Test
    fun aSinkIsServedOnlyForTheLengthOfItsCall() {
        val drain = StandingDrainSink()
        val inbox = StandingInboxSink()
        val none = NativeLong(0)
        var drained = 0
        var polled = 0

        assertFailsWith<IllegalStateException> {
            drain.serving(DrainSink { _, _, _, _ -> drained += 1 }) {
                drain.invoke(null, 1, null, none)
                error("the native call failed")
            }
        }
        assertEquals(1.toByte(), inbox.serving(InboxSink { _, _, _, _, _, _, _, _ -> polled += 1; 1 }) {
            inbox.invoke(null, null, null, null, null, none, 0, 0)
        })

        // Nothing is being served now: a late call is dropped, and an item is reported as not accepted.
        drain.invoke(null, 2, null, none)
        assertEquals(0.toByte(), inbox.invoke(null, null, null, null, null, none, 0, 0))
        assertEquals(1, drained)
        assertEquals(1, polled)
    }

    private companion object {
        /** A pass makes 21 calls that take a callback, so this is 420,000 of them. */
        const val PASSES = 20_000
        const val MESSAGES = 20
        const val REKEYS = 50
    }
}
