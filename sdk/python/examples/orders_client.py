import sys
from hop_endpoint import HopEndpoint, dial

if len(sys.argv) < 2:
    sys.exit("usage: orders_client.py <contact code> [host] [port]")
code = sys.argv[1]
host = sys.argv[2] if len(sys.argv) > 2 else "localhost"
port = int(sys.argv[3]) if len(sys.argv) > 3 else 9944

client = HopEndpoint()
dial(client, host, port)

for order_id, qty in [("van-7-1", 2), ("van-7-2", 4)]:
    res = client.request(code, "parts/orders", "reserve", {"id": order_id, "part": "belt-a42", "qty": qty})
    answer = res.json()
    print(res.status, answer.get("error") or f"reserved {answer['qty']} x {answer['part']}, {answer['left']} left")
client.close()
