// The parts desk: a technician in a basement reserves a part from their van's stock list.
//
// `servePartsDesk` answers on one runtime and `orderParts` calls it from another. `main` runs both in
// one process over a `Wire`. In an app, register your BLE, LAN or relay bearers instead and keep
// calling `tick` and `pump`; the other calls do not change.

import org.json.JSONObject
import sh.hopme.Bearer
import sh.hopme.HopNode
import sh.hopme.HopReply
import sh.hopme.HopRole
import sh.hopme.HopRuntime
import sh.hopme.LinkSink

/** The server side. Give `desk.node.contactCode()` to whoever orders. */
fun servePartsDesk(desk: HopRuntime) {
    val stock = mutableMapOf("belt-a42" to 5)
    val placed = mutableMapOf<String, String>() // order id -> answer, so a repeat is not reserved twice

    // Handlers share one background thread, so the maps need no lock.
    desk.on("parts/orders") { request ->
        val order = JSONObject(request.text)
        val id = order.getString("id")
        val part = order.getString("part")
        val qty = order.getInt("qty")

        placed[id]?.let { return@on HopReply(201, it) }
        val left = stock[part] ?: 0
        if (qty > left) return@on HopReply(409, JSONObject().put("error", "only $left left").toString())

        stock[part] = left - qty
        val receipt = JSONObject().put("part", part).put("qty", qty).put("left", left - qty).toString()
        placed[id] = receipt
        HopReply(201, receipt)
    }
}

/** The client side: reserve 2 belts, then 4 more, and describe each answer. */
fun orderParts(van: HopRuntime, code: String, print: (String) -> Unit, done: () -> Unit) {
    fun order(id: String, qty: Int, next: () -> Unit) {
        val body = JSONObject().put("id", id).put("part", "belt-a42").put("qty", qty).toString()
        van.request(code, "parts/orders", "reserve", body) { result ->
            result.onSuccess { reply ->
                val answer = JSONObject(reply.text)
                print(
                    if (reply.status == 201) {
                        "201 reserved ${answer.getInt("qty")} x ${answer.getString("part")}, ${answer.getInt("left")} left"
                    } else {
                        "${reply.status} ${answer.getString("error")}"
                    },
                )
                next()
            }.onFailure {
                print(it.message ?: it.toString())
                done()
            }
        }
    }
    // One after the other: the second answer depends on what the first one left.
    order("van-7-1", 2) { order("van-7-2", 4, done) }
}

/** Stands in for a radio: two bearers that hand each other their bytes. */
private class Wire(private val role: HopRole) : Bearer {
    override var sink: LinkSink? = null
    override val transportName = "Wire"
    lateinit var far: Wire
    override fun start() {
        sink?.linkUp(1, role, ByteArray(0))
    }
    override fun stop() {
        sink?.linkDown(1)
    }
    override fun send(bytes: ByteArray, link: Long) {
        far.sink?.linkBytes(1, bytes)
    }
}

fun partsDesk(print: (String) -> Unit) {
    HopNode.ephemeral().use { deskNode ->
        HopNode.ephemeral().use { vanNode ->
            val desk = HopRuntime(deskNode)
            val van = HopRuntime(vanNode)
            val deskWire = Wire(HopRole.ACCEPTOR)
            val vanWire = Wire(HopRole.DIALER)
            deskWire.far = vanWire
            vanWire.far = deskWire
            desk.register(deskWire)
            van.register(vanWire)
            desk.start()
            van.start()

            var finished = false
            servePartsDesk(desk)
            orderParts(van, deskNode.contactCode(), print) { finished = true }

            while (!finished) {
                val now = System.currentTimeMillis()
                desk.tick(now)
                van.tick(now)
                desk.pump()
                van.pump()
                Thread.sleep(10)
            }
            desk.stop()
            van.stop()
        }
    }
}

fun main() = partsDesk(::println)
