// A technician reserves a part from their van's stock list: two calls to the `parts/orders` service of a
// parts desk, whose contact code they were given. Run it with a started HopClient.

package sh.hopme.compose.examples

import sh.hopme.compose.HopClient
import sh.hopme.compose.HopTimeoutException

suspend fun reserveParts(client: HopClient, code: String, print: (String) -> Unit = ::println) {
    for ((id, qty) in listOf("van-7-1" to 2, "van-7-2" to 4)) {
        val order = """{"id":"$id","part":"belt-a42","qty":$qty}"""
        try {
            val reply = client.request(code, "parts/orders", "reserve", order)
            val error = field(reply.text, "error")
            val answer = error ?: "reserved ${field(reply.text, "qty")} x ${field(reply.text, "part")}, " +
                "${field(reply.text, "left")} left"
            print("${reply.status} $answer")
        } catch (e: HopTimeoutException) {
            // Not cancelled: the desk may still get it. It answers a repeated order id the same way.
            print("no answer yet for $id")
        }
    }
}

// One flat JSON field, to keep the example free of a JSON dependency. Use your JSON library in an app.
private fun field(json: String, name: String): String? =
    Regex("\"$name\"\\s*:\\s*\"?([^\",}]*)").find(json)?.groupValues?.get(1)
