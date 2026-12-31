// Parts desk: a technician in a basement reserves a part from their van's stock list. Run
// `serveParts` on the phone that holds the stock, then pass its contact code to `orderParts` on the
// technician's phone.

import { Hop, reply, type HopNode } from "@hop-mesh/react-native";

interface Order {
  id: string;
  part: string;
  qty: number;
}

export async function serveParts(): Promise<HopNode> {
  const stock: Record<string, number> = { "belt-a42": 5 };
  const placed = new Map<string, object>(); // order id -> receipt, so a repeat is not reserved twice
  const server = await Hop.ephemeral();

  server.on("parts/orders", (req) => {
    const { id, part, qty } = req.json<Order>();
    if (!placed.has(id)) {
      const left = stock[part] ?? 0;
      if (qty > left) return reply(409, { error: `only ${left} left` });
      stock[part] = left - qty;
      placed.set(id, { part, qty, left: stock[part] });
    }
    return reply(201, placed.get(id));
  });

  await server.start();
  console.log(`contact code: ${await server.contactCode()}`);
  return server;
}

export async function orderParts(code: string): Promise<void> {
  const client = await Hop.ephemeral();
  await client.start();
  for (const [id, qty] of [["van-7-1", 2], ["van-7-2", 4]] as const) {
    const body = { id, part: "belt-a42", qty };
    const res = await client.request({ to: code, service: "parts/orders", method: "reserve", body });
    const answer = res.json();
    console.log(res.status, answer.error ?? `reserved ${answer.qty} x ${answer.part}, ${answer.left} left`);
  }
  await client.close();
}
