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
        override fun write(bytes: ByteArray): Boolean {
            check(outstanding == null)
            outstanding = "write"
            writes.add(bytes)
            return true
        }
        override fun read(): Boolean {
            check(outstanding == null)
            outstanding = "read"
            return true
        }
        override fun schedule(delayMs: Long, action: () -> Unit) { assertEquals(10_000L, delayMs); timer = action }
        override fun received(bytes: ByteArray) { received++ }
        override fun failed() { failures++ }
        fun wrote(s: MeshRadioSession) { assertEquals("write", outstanding); outstanding = null; s.written(true) }
        fun read(s: MeshRadioSession, bytes: ByteArray) { assertEquals("read", outstanding); outstanding = null; s.readComplete(bytes, true) }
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
