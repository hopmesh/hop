package sh.hopme.bearers.meshtastic

import org.junit.Assert.*
import org.junit.Test

class MeshRadioSessionTest {
    private class Port : MeshRadioPort {
        var outstanding: String? = null
        val writes = mutableListOf<ByteArray>()
        var received = 0
        var failures = 0
        var timer: (() -> Unit)? = null
        val timers = mutableListOf<() -> Unit>()
        var configured = 0
        var onReceive: (() -> Unit)? = null
        var rejectWrite = false
        var rejectRead = false
        override fun write(bytes: ByteArray): Boolean {
            check(outstanding == null)
            if (rejectWrite) return false
            outstanding = "write"
            writes.add(bytes)
            return true
        }
        override fun read(): Boolean {
            check(outstanding == null)
            if (rejectRead) return false
            outstanding = "read"
            return true
        }
        override fun schedule(delayMs: Long, action: () -> Unit) {
            assertEquals(10_000L, delayMs); timer = action; timers.add(action)
        }
        override fun received(bytes: ByteArray) { received++; onReceive?.invoke() }
        override fun configured() { configured++ }
        override fun failed() { failures++ }
        fun wrote(s: MeshRadioSession) { assertEquals("write", outstanding); outstanding = null; s.written(true) }
        fun read(s: MeshRadioSession, bytes: ByteArray) { assertEquals("read", outstanding); outstanding = null; s.readComplete(bytes, true) }
    }

    @Test fun rejectsOversizedNestedQueueField() {
        val malformed = byteArrayOf(0x0a) + ByteArray(9) { 0xff.toByte() } + byteArrayOf(1)
        assertNull(MeshtasticProto.decodeFromRadio(ProtoWriter().bytesField(11, malformed).toBytes()))
    }

    @Test fun readBudgetsDependOnMatchingNonce() {
        val p = Port(); val s = MeshRadioSession(p)
        s.send(MeshtasticProto.encodeWantConfig(9), 9); p.wrote(s)
        p.read(s, ProtoWriter().varintField(7, 8).toBytes())
        repeat(70) { p.read(s, byteArrayOf(8, 1)) }
        assertEquals(0, p.configured)
        p.read(s, ProtoWriter().varintField(7, 9).toBytes())
        assertEquals(1, p.configured)
        repeat(64) { p.read(s, byteArrayOf(8, 1)) }
        p.read(s, byteArrayOf(8, 1))
        assertEquals(1, p.failures)

        val p2 = Port(); val s2 = MeshRadioSession(p2)
        s2.send(MeshtasticProto.encodeWantConfig(9), 9); p2.wrote(s2)
        repeat(1024) { p2.read(s2, byteArrayOf(8, 1)) }
        assertEquals(0, p2.failures)
        p2.read(s2, byteArrayOf(8, 1))
        assertEquals(1, p2.failures)
    }

    @Test fun staleTimersAndCancellationCannotResumeWrites() {
        val p = Port(); val s = MeshRadioSession(p)
        val zero = ProtoWriter().bytesField(11, byteArrayOf()).toBytes()
        s.send(MeshtasticProto.encodeWantConfig(9), 9); p.wrote(s)
        p.read(s, zero); p.read(s, zero); p.read(s, byteArrayOf())
        s.send(byteArrayOf(42))
        p.timers[0]()
        assertNull(p.outstanding)
        s.close()
        p.timers[1]()
        assertNull(p.outstanding)
    }

    @Test fun failedReadAndWriteStopTheSession() {
        val p = Port(); val s = MeshRadioSession(p)
        p.rejectWrite = true
        s.send(MeshtasticProto.encodeWantConfig(9), 9)
        assertEquals(1, p.failures)
        val q = Port(); val t = MeshRadioSession(q)
        t.send(MeshtasticProto.encodeWantConfig(9), 9)
        q.rejectRead = true
        q.wrote(t)
        assertEquals(1, q.failures)
    }

    @Test fun failedCompletionStopsTheSession() {
        val p = Port(); val s = MeshRadioSession(p)
        s.send(MeshtasticProto.encodeWantConfig(9), 9)
        p.outstanding = null
        s.written(false)
        assertEquals(1, p.failures)
        val q = Port(); val t = MeshRadioSession(q)
        t.send(MeshtasticProto.encodeWantConfig(9), 9); q.wrote(t)
        q.outstanding = null
        t.readComplete(null, false)
        assertEquals(1, q.failures)
    }

    @Test fun receiveCallbackCannotOvertakeDrain() {
        val p = Port(); val s = MeshRadioSession(p)
        s.send(MeshtasticProto.encodeWantConfig(9), 9); p.wrote(s)
        p.onReceive = { s.send(byteArrayOf(42)); p.onReceive = null }
        p.read(s, byteArrayOf(8, 1))
        assertEquals("read", p.outstanding)
        p.read(s, byteArrayOf())
        assertEquals("write", p.outstanding)
    }

    @Test fun configurationPrecedesEarlyPackets() {
        val p = Port(); val s = MeshRadioSession(p)
        s.send(byteArrayOf(42))
        assertNull(p.outstanding)
        val config = MeshtasticProto.encodeWantConfig(9)
        s.send(config, 9)
        assertArrayEquals(config, p.writes.single())
        p.wrote(s); p.read(s, byteArrayOf())
        assertArrayEquals(byteArrayOf(42), p.writes.last())
    }

    @Test fun fiveWritesWaitForCompletionAndDrain() {
        val p = Port(); val s = MeshRadioSession(p)
        s.send(MeshtasticProto.encodeWantConfig(9), 9)
        repeat(5) { s.send(byteArrayOf(it.toByte())) }
        assertEquals(1, p.writes.size)
        p.wrote(s); p.read(s, byteArrayOf())
        repeat(5) { i ->
            assertEquals(i + 2, p.writes.size)
            assertArrayEquals(byteArrayOf(i.toByte()), p.writes.last())
            p.wrote(s); p.read(s, byteArrayOf())
        }
        assertNull(p.outstanding)
    }

    @Test fun longConfigDumpSurvivesUntilMatchingCompletion() {
        val p = Port(); val s = MeshRadioSession(p)
        s.send(MeshtasticProto.encodeWantConfig(9), 9); p.wrote(s)
        repeat(300) { p.read(s, ProtoWriter().varintField(99, it.toLong()).toBytes()) }
        p.read(s, ProtoWriter().varintField(7, 9).toBytes())
        p.read(s, byteArrayOf())
        assertEquals(301, p.received)
        assertEquals(0, p.failures)
    }

    @Test fun stalledQueueResumesAfterTimeout() {
        val p = Port(); val s = MeshRadioSession(p)
        s.send(MeshtasticProto.encodeWantConfig(9), 9); p.wrote(s)
        p.read(s, ProtoWriter().bytesField(11, byteArrayOf()).toBytes()); p.read(s, byteArrayOf())
        s.send(byteArrayOf(42))
        assertNull(p.outstanding)
        p.timer!!.invoke()
        assertEquals("write", p.outstanding)
    }

    @Test fun notificationDuringReadIsNotLost() {
        val p = Port(); val s = MeshRadioSession(p)
        s.send(MeshtasticProto.encodeWantConfig(9), 9); p.wrote(s)
        s.notification()
        p.read(s, byteArrayOf())
        assertEquals("read", p.outstanding)
        p.read(s, byteArrayOf())
        assertNull(p.outstanding)
    }

    @Test fun acknowledgeUnicastOnly() {
        fun acknowledgement(dest: Long): Long? {
            val wrapper = ProtoReader(MeshtasticProto.encodeToRadioPacket(1, dest, 2, 3, byteArrayOf()))
            wrapper.readTag()
            val packet = ProtoReader(wrapper.readBytes()!!)
            while (true) {
                val (field, wire) = packet.readTag() ?: return null
                if (field == 10 && wire == 0) return packet.readVarint()
                assertTrue(packet.skip(wire))
            }
        }
        assertEquals(1L, acknowledgement(2))
        assertNull(acknowledgement(MESH_BROADCAST_ADDR))
    }

    @Test fun queueStatusStallsAndResumesWrites() {
        val p = Port(); val s = MeshRadioSession(p)
        s.send(MeshtasticProto.encodeWantConfig(9), 9); p.wrote(s)
        p.read(s, ProtoWriter().bytesField(11, ProtoWriter().varintField(2, 0).toBytes()).toBytes())
        p.read(s, byteArrayOf())
        s.send(byteArrayOf(42))
        assertNull(p.outstanding)
        s.notification()
        p.read(s, ProtoWriter().bytesField(11, ProtoWriter().varintField(2, 1).toBytes()).toBytes())
        p.read(s, byteArrayOf())
        assertEquals("write", p.outstanding)
    }
}
