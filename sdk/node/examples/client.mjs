// Calls a self-hosted Hop endpoint over TCP using the contact code printed by server.mjs.
//   node examples/client.mjs <contact-code> [host] [port]
import { HopEndpoint } from '../lib/endpoint.mjs'
import { dial } from '../lib/tcp-bearer.mjs'

const [contactCode, host = 'localhost', port = '9944'] = process.argv.slice(2)
if (!contactCode) {
  console.error('usage: node examples/client.mjs <contact-code> [host] [port]')
  process.exit(2)
}

const client = new HopEndpoint({ name: 'client' })
const address = client.learnContactCode(contactCode)
dial(client, host, Number(port))

try {
  const res = await client.request(address, 'acme/orders', 'create', { item: 'widget', qty: 3 })
  console.log(`<- ${res.status}`, res.body.toString())
  res.accept()
} catch (e) {
  console.error('request failed:', e.message)
  process.exitCode = 1
} finally {
  client.close()
}
