// The reply contract: what a handler returns, what a caller gets, and what a failure costs. Every test
// runs two real endpoints over the in-process bearer.
import assert from 'node:assert/strict'
import { once } from 'node:events'
import { setTimeout as sleep } from 'node:timers/promises'
import test from 'node:test'
import { HopEndpoint, HopTimeoutError, connectInProcess } from '../lib/endpoint.mjs'

function pair(t) {
  const server = new HopEndpoint({ tickMs: 5 })
  const client = new HopEndpoint({ tickMs: 5 })
  t.after(() => {
    server.close()
    client.close()
  })
  connectInProcess(server, client)
  const errors = []
  server.on('error', (e) => errors.push(e))
  const call = (service, args, options) => client.request(server.contactCode, service, 'm', args, options)
  return { server, client, errors, call }
}

test('a slow async handler runs once, in either form', async (t) => {
  const { server, errors, call } = pair(t)
  const runs = { returns: 0, replies: 0 }
  server.on('returns', async () => {
    runs.returns += 1
    await sleep(600)
    return 'slow'
  })
  server.on('replies', async (req, reply) => {
    runs.replies += 1
    await sleep(600)
    reply(201, 'slow')
  })
  const [a, b] = await Promise.all([call('returns'), call('replies')])
  assert.deepEqual([a.status, a.text, b.status, b.text], [200, 'slow', 201, 'slow'])
  assert.deepEqual(runs, { returns: 1, replies: 1 })
  assert.deepEqual(errors, [])
})

test('a returned body is 200, nothing is 204, and the first reply wins', async (t) => {
  const { server, call } = pair(t)
  let second
  server.on('object', (req) => ({ echo: req.json() }))
  server.on('nothing', () => {})
  server.on('rest', (...[, reply]) => {
    reply(409, { error: 'taken' })
    try {
      reply(200)
    } catch (e) {
      second = e
    }
    return 'ignored'
  })
  const object = await call('object', { qty: 2 })
  assert.equal(object.status, 200)
  assert.deepEqual(object.json(), { echo: { qty: 2 } })
  const nothing = await call('nothing')
  assert.deepEqual([nothing.status, nothing.body.length, nothing.accept()], [204, 0, true])
  const rest = await call('rest')
  assert.deepEqual([rest.status, rest.json()], [409, { error: 'taken' }])
  assert.match(second.message, /reply already sent/)
})

test('a handler that keeps throwing is tried 3 times, then the caller gets 500', async (t) => {
  const { server, errors, call } = pair(t)
  const attempts = []
  server.on('parse', (req) => {
    attempts.push(Date.now())
    return req.json()
  })
  const bad = await call('parse', 'not json')
  assert.deepEqual([bad.status, bad.text], [500, 'the handler failed'])
  assert.equal(attempts.length, 3)
  assert.ok(attempts[2] - attempts[1] >= 990, 'the third attempt waits a second')
  assert.equal(errors.length, 3)
  const good = await call('parse', '{"ok":true}')
  assert.deepEqual(good.json(), { ok: true })
})

test('a throwing handler with no error listener does not kill the process', async (t) => {
  const reported = t.mock.method(console, 'error', () => {})
  const server = new HopEndpoint({ tickMs: 5 })
  const client = new HopEndpoint({ tickMs: 5 })
  t.after(() => {
    server.close()
    client.close()
  })
  connectInProcess(server, client)
  server.on('boom', async () => {
    throw new Error('secret detail')
  })
  const res = await client.request(server.contactCode, 'boom', 'm')
  assert.deepEqual([res.status, res.text], [500, 'the handler failed'])
  assert.equal(reported.mock.callCount(), 3)
})

test('a body that cannot be encoded or sent is one error, one run and a 500', async (t) => {
  const { server, errors, call } = pair(t)
  const runs = { bigint: 0, huge: 0 }
  server.on('bigint', () => {
    runs.bigint += 1
    return { total: 1n }
  })
  server.on('huge', (req, reply) => {
    runs.huge += 1
    reply(200, Buffer.alloc(17 * 1024 * 1024))
  })
  for (const service of ['bigint', 'huge']) {
    const res = await call(service)
    assert.deepEqual([res.status, res.text], [500, 'the handler failed'])
  }
  await sleep(100)
  assert.deepEqual(runs, { bigint: 1, huge: 1 })
  assert.equal(errors.length, 2)
})

test('an unknown service is answered 404 and does not use up the queue', async (t) => {
  const { server, call } = pair(t)
  server.on('known', () => 'here')
  // 64 is the most one sender may have queued at a server, so 70 goes as two waves.
  for (const wave of [64, 6]) {
    const missing = await Promise.all(Array.from({ length: wave }, () => call('missing')))
    assert.deepEqual([...new Set(missing.map((r) => `${r.status} ${r.text}`))], ['404 no such service'])
  }
  assert.equal((await call('known')).text, 'here')
})

test('a handler registered just after the request arrives still answers it', async (t) => {
  const { server, call } = pair(t)
  server.on('other', () => {})
  const pending = call('late')
  await sleep(500)
  server.on('late', () => 'in time')
  const res = await pending
  assert.deepEqual([res.status, res.text], [200, 'in time'])
})

test('an unhandled listener decides instead of the 404, and is asked once', async (t) => {
  const { server, call } = pair(t)
  server.on('other', () => {})
  let asked = 0
  server.on('unhandled', async (req, reply) => {
    asked += 1
    await sleep(2200)
    reply(202, req.service)
  })
  const res = await call('anything')
  assert.deepEqual([res.status, res.text, asked], [202, 'anything', 1])
})

test('80 calls succeed without accept()', async (t) => {
  const { server, call } = pair(t)
  server.on('n', (req) => req.text)
  for (let i = 0; i < 80; i++) assert.equal((await call('n', String(i), { timeoutMs: 3000 })).text, String(i))
})

test('a timeout names the request, and the late response does not use up the queue', async (t) => {
  const { server, call } = pair(t)
  const replies = []
  server.on('later', (req, reply) => {
    replies.push(reply)
  })
  server.on('now', () => 'ok')
  const failures = await Promise.all(
    Array.from({ length: 64 }, () => call('later', '', { timeoutMs: 1000 }).catch((e) => e)),
  )
  assert.ok(failures.every((e) => e instanceof HopTimeoutError && e.requestId.length === 32))
  assert.equal(replies.length, 64, 'a deferred reply is delivered to the handler once')
  for (const reply of replies) reply(200, 'late')
  await sleep(300)
  for (let i = 0; i < 10; i++) assert.equal((await call('now', '', { timeoutMs: 3000 })).text, 'ok')
})

test('a handler may call another endpoint', async (t) => {
  const { server, call } = pair(t)
  const stock = new HopEndpoint({ tickMs: 5 })
  t.after(() => stock.close())
  connectInProcess(server, stock, { la: 33, lb: 44 })
  stock.on('count', () => '5')
  server.on('order', async () => `left ${(await server.request(stock.contactCode, 'count', 'm')).text}`)
  assert.equal((await call('order')).text, 'left 5')
})

test('a request that cannot be sent rejects at once', async (t) => {
  const { server, client } = pair(t)
  await assert.rejects(client.request(server.addressBytes, 's', 'm'), /unknown address/)
  await assert.rejects(client.request('hop2:nonsense', 's', 'm'), /invalid contact code/)
  client.close()
  await assert.rejects(client.request(server.contactCode, 's', 'm'), /endpoint is closed/)
})

test('a reply after close does nothing', async (t) => {
  const { server, call } = pair(t)
  let started
  const running = new Promise((resolve) => (started = resolve))
  let finish
  server.on('slow', async (req, reply) => {
    started()
    await new Promise((resolve) => (finish = resolve))
    assert.equal(reply(200), false)
  })
  call('slow', '', { timeoutMs: 100 }).catch(() => {})
  await running
  server.close()
  finish()
  await sleep(20)
})

test('a message is delivered once, and reply is a new message to the sender', async (t) => {
  const { server, client } = pair(t)
  let deliveries = 0
  server.on('message', async (message) => {
    deliveries += 1
    await sleep(300)
    message.reply(`re: ${message.body}`)
    message.accept()
  })
  const answered = once(client, 'message')
  assert.equal(client.send(server.contactCode, 'hello').length, 32)
  const [answer] = await answered
  assert.deepEqual([answer.body.toString(), answer.contentType, answer.from], ['re: hello', 'text/plain', server.address])
  answer.accept()
  await sleep(100)
  assert.equal(deliveries, 1)
})
