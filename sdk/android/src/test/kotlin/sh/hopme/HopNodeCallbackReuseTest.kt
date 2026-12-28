package sh.hopme

import com.sun.jna.Callback
import com.sun.jna.CallbackReference
import com.sun.jna.NativeLong
import java.lang.reflect.InvocationHandler
import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Method
import java.lang.reflect.Proxy
import java.util.IdentityHashMap
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

/**
 * #562: libhop is only ever handed the ten callback objects in [StandingSinks].
 *
 * Every callback OBJECT that JNA is given costs a native trampoline, and on Android a JNI global
 * reference that is never released. One object per call cost an Android host its 51,200 global
 * references in about forty minutes of draining and polling.
 */
class HopNodeCallbackReuseTest {

    /** Stands in front of the bound library and notes every callback object a native call is handed. */
    private class Handoffs(private val bound: CHop) : InvocationHandler {
        /** Each callback object seen, with the first native that was handed it. */
        val seen = IdentityHashMap<Callback, String>()

        /** Every native that was handed a callback, and how many times in all. */
        val natives = HashSet<String>()
        var count = 0

        val library: CHop =
            Proxy.newProxyInstance(CHop::class.java.classLoader, arrayOf(CHop::class.java), this) as CHop

        override fun invoke(proxy: Any, method: Method, args: Array<out Any?>?): Any? {
            for (arg in args.orEmpty()) {
                if (arg is Callback) {
                    seen.putIfAbsent(arg, method.name)
                    natives += method.name
                    count += 1
                }
            }
            try {
                return method.invoke(bound, *args.orEmpty())
            } catch (e: InvocationTargetException) {
                throw e.targetException
            }
        }
    }

    /** The natives of the C interface that take a callback, read from the interface itself. */
    private fun nativesThatTakeACallback(): Set<String> =
        CHop::class.java.methods
            .filter { native -> native.parameterTypes.any { Callback::class.java.isAssignableFrom(it) } }
            .map { it.name }
            .toSet()

    @Test
    fun everyNativeCallIsHandedOneOfTheStandingCallbacks() {
        assumeLibhop()
        val bound = HopNode.C
        lateinit var handoffs: Handoffs
        val arrived = HashSet<String>()
        var sent = 0

        HopNode.interposing({ library -> Handoffs(library).also { handoffs = it }.library }) {
            HopNode.ephemeral().use { a ->
                HopNode.ephemeral().use { b ->
                    val loop = DirectLoopback(a, b)
                    loop.handshake()
                    assertNotNull(a.hpsRegister("lobby", HpsKind.CHANNEL, HpsAccess.OPEN, HpsVisibility.PRIVATE))
                    val bAddr = b.address()
                    assertNotNull(a.learnContactCode(b.contactCode()))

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
                            node.pollIdentityEvents()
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

                    repeat(PASSES) { i ->
                        if (i % (PASSES / MESSAGES) == 0) {
                            assertNotNull(a.send(bAddr, body = "message $sent".toByteArray()))
                            sent += 1
                        }
                        pass()
                        if (i < REKEYS) a.hpsRekey("lobby")
                    }
                    repeat(200) { pass() }
                }
            }
            // A node that is opened later is handed the same objects, and so is the one after it.
            repeat(LATER_NODES) {
                HopNode.ephemeral().use { node ->
                    node.tick(1_700_000_000_000L)
                    node.drainOutgoing { _, _ -> }
                    node.pollInbox { }
                    node.hpsMyTopics()
                }
            }
        }

        assertSame(bound, HopNode.C, "the bound library is put back")
        val strangers = handoffs.seen.filterKeys { handed -> StandingSinks.all.none { it === handed } }
        assertTrue(strangers.isEmpty(), "a native call was handed a callback of its own: ${strangers.values.sorted()}")
        assertEquals(
            nativesThatTakeACallback(), handoffs.natives,
            "every native that takes a callback belongs in this test's pass",
        )
        assertTrue(handoffs.count >= PASSES * 21, "the pass handed over only ${handoffs.count} callbacks")
        // The callbacks that were reused are the ones that carried these.
        assertEquals(MESSAGES, sent)
        assertEquals((0 until MESSAGES).map { "message $it" }.toSet(), arrived)
    }

    /** What the fix rests on: JNA makes a trampoline per callback OBJECT, and none for one it knows. */
    @Test
    fun jnaMakesATrampolineForEachNewCallbackObjectAndNoneForAKnownOne() {
        val marks = ArrayList<Long>()
        val one = DrainSink { _, link, _, _ -> marks += link }
        val other = DrainSink { _, link, _, _ -> marks += -link }

        assertEquals(CallbackReference.getFunctionPointer(one), CallbackReference.getFunctionPointer(one))
        assertNotEquals(CallbackReference.getFunctionPointer(one), CallbackReference.getFunctionPointer(other))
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

    @Test
    fun aSinkServedOnOneThreadIsNotAnotherThreads() {
        val standing = StandingDrainSink()
        val none = NativeLong(0)
        val mine = ArrayList<Long>()
        val theirs = ArrayList<Long>()

        standing.serving(DrainSink { _, link, _, _ -> mine += link }) {
            val other = thread {
                // Nothing is served on this thread, so this call is dropped and not handed to ours.
                standing.invoke(null, 1, null, none)
                standing.serving(DrainSink { _, link, _, _ -> theirs += link }) {
                    standing.invoke(null, 2, null, none)
                }
            }
            other.join(5_000)
            assertFalse(other.isAlive)
            standing.invoke(null, 3, null, none)
        }

        assertEquals(listOf(3L), mine)
        assertEquals(listOf(2L), theirs)
    }

    private companion object {
        /** A pass makes 21 calls that take a callback, so this is 42,000 of them. */
        const val PASSES = 2_000
        const val MESSAGES = 20
        const val REKEYS = 50
        const val LATER_NODES = 20
    }
}
