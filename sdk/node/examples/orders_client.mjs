import { HopEndpoint } from '@hop-mesh/endpoint'
import { dial } from '@hop-mesh/endpoint/tcp'

const [code, host = 'localhost', port = '9944'] = process.argv.slice(2)
const client = new HopEndpoint()
dial(client, host, Number(port))

for (const [id, qty] of [['van-7-1', 2], ['van-7-2', 4]]) {
  const res = await client.request(code, 'parts/orders', 'reserve', { id, part: 'belt-a42', qty })
  const answer = res.json()
  console.log(res.status, answer.error ?? `reserved ${answer.qty} x ${answer.part}, ${answer.left} left`)
}
client.close()
