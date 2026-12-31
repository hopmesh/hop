import { HopEndpoint } from '@hop-mesh/endpoint'
import { listen } from '@hop-mesh/endpoint/tcp'

const stock = { 'belt-a42': 5 }
const placed = new Map() // order id -> answer, so a repeat is not reserved twice
const server = new HopEndpoint()

server.on('parts/orders', (req, reply) => {
  const { id, part, qty } = req.json()
  if (!placed.has(id)) {
    const left = stock[part] ?? 0
    if (qty > left) return reply(409, { error: `only ${left} left` })
    stock[part] = left - qty
    placed.set(id, { part, qty, left: stock[part] })
  }
  reply(201, placed.get(id))
})

await listen(server, Number(process.env.PORT || 9944))
console.log(`contact code: ${server.contactCode}`)
