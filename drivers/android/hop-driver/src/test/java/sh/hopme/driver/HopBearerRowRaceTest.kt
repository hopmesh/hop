package sh.hopme.driver

import android.os.Looper
import androidx.compose.runtime.snapshots.Snapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.robolectric.Shadows.shadowOf
import uniffi.hop.InboxMessage
import uniffi.hop.MessageStatus
import java.time.Duration

/**
 * The message list belongs to main. Core reads it, works out what goes, and posts that to main,
 * so main can change the list in between. A row the user adds in that gap has to stay: it is the
 * only thing that asks the node whether the message was delivered.
 */
class HopBearerRowRaceTest : DriverTestBase() {
    private fun peer(b: Byte = 9) = HopBearer.Peer(ByteArray(32) { b }, "Bob", 0u)

    private fun texts() = bearer.messages.map { it.text }

    /** Core runs on for [millis] while main is busy: what core posts to main waits. */
    private fun coreAlone(millis: Long) {
        Snapshot.sendApplyNotifications()
        shadowOf(bearer.coreLooper).idleFor(Duration.ofMillis(millis))
    }

    private fun mainCatchesUp() {
        shadowOf(Looper.getMainLooper()).idle()
        Snapshot.sendApplyNotifications()
    }

    private fun theNodeReportsEverythingDelivered() {
        for (row in bearer.messages) row.bundleId?.let {
            fake.statuses[it.toList()] =
                MessageStatus(relayed = 1u, delivered = true, deliveryHops = 2u, deliveryMs = 5u)
        }
        bearer.setForeground(true)
        settle()
    }

    @Test fun aMessageSentWhileTheListIsBeingSavedKeepsItsRow() {
        bearer.send("earlier", peer())
        settle()
        bearer.setForeground(true)      // any pump schedules the save
        coreAlone(1_200)                // the save reads the list
        bearer.send("just now", peer()) // main adds a row before it gets to what the save posted
        mainCatchesUp()
        assertEquals(listOf("earlier", "just now"), texts())
        settle()
        assertEquals(2, fake.sentMessages.size)
        theNodeReportsEverythingDelivered()
        assertTrue("both are shown delivered", bearer.messages.all { it.delivered })
    }

    @Test fun aMessageSentWhileOneComesInKeepsItsRow() {
        bearer.appInForeground = true
        settle()
        fake.pendingInbox.add(
            InboxMessage(
                id = ByteArray(32) { 4 }, from = ByteArray(32) { 5 }, contentType = "text/plain",
                body = "incoming".toByteArray(), hops = 2u, createdAt = 1uL, trace = emptyList(),
            ),
        )
        bearer.setPrivateMode(true)     // ends in a pump, which takes the message in
        coreAlone(0)
        bearer.send("just now", peer())
        mainCatchesUp()
        settle()
        assertEquals(setOf("incoming", "just now"), texts().toSet())
    }

    @Test fun aMessageSentWhileAChatIsDeletedKeepsItsRow() {
        bearer.send("to go", peer(7))
        settle()
        bearer.deleteConversation(peer(7))
        coreAlone(0)
        bearer.send("just now", peer())
        mainCatchesUp()
        settle()
        assertEquals(listOf("just now"), texts())
    }

    @Test fun aChatDeletedAsAMessageLeavesDoesNotCostItsBundleId() {
        bearer.send("to go", peer(7))
        settle()
        bearer.send("just now", peer())
        bearer.deleteConversation(peer(7))
        coreAlone(0)                    // the node takes the message, then the chat goes
        mainCatchesUp()
        settle()
        assertEquals(listOf("just now"), texts())
        assertNotNull("without it nobody asks for its receipt", bearer.messages.single().bundleId)
    }
}
