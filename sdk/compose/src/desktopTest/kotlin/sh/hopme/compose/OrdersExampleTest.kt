package sh.hopme.compose

import kotlinx.coroutines.test.runTest
import sh.hopme.compose.examples.reserveParts
import kotlin.test.Test
import kotlin.test.assertEquals

class OrdersExampleTest {
    @Test
    fun theSharedExamplePrintsBothAnswers() = runTest {
        val engine = FakeHopEngine()
        engine.service = { request ->
            if (engine.requests.size == 1) {
                201 to """{"part": "belt-a42", "qty": 2, "left": 3}"""
            } else {
                409 to """{"error":"only 3 left"}"""
            }
        }
        val client = HopClient(engine, backgroundScope)
        client.start()
        val printed = mutableListOf<String>()

        reserveParts(client, "hop2:desk") { printed += it }

        assertEquals(listOf("201 reserved 2 x belt-a42, 3 left", "409 only 3 left"), printed)
        assertEquals(
            """{"id":"van-7-2","part":"belt-a42","qty":4}""",
            engine.requests.last().args.decodeToString(),
        )
    }
}
