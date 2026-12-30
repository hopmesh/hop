import os, threading
from hop_endpoint import HopEndpoint, listen

stock, placed = {"belt-a42": 5}, {}
server = HopEndpoint()

@server.on("parts/orders")
def reserve(req, reply):
    order = req.json()
    if order["id"] not in placed:
        left = stock.get(order["part"], 0)
        if order["qty"] > left:
            return reply(409, {"error": f"only {left} left"})
        stock[order["part"]] = left - order["qty"]
        placed[order["id"]] = {"part": order["part"], "qty": order["qty"], "left": stock[order["part"]]}
    reply(201, placed[order["id"]])

listen(server, int(os.environ.get("PORT", "9944")))
print(f"contact code: {server.contact_code}", flush=True)
threading.Event().wait()
