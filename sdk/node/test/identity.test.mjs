import assert from 'node:assert/strict'
import test from 'node:test'
import { HopEndpoint } from '../lib/endpoint.mjs'

test('contact code and identity event', () => {
  const alice = new HopEndpoint({ tickMs: 1000 })
  const bob = new HopEndpoint({ tickMs: 1000 })
  try {
    const address = bob.learnContactCode(alice.contactCode)
    assert.deepEqual(address, alice.addressBytes)
    assert.deepEqual(bob.resolveAddress(address), alice.legacyAddressBytes)
    const [event] = bob.pollIdentityEvents()
    assert.equal(event.kind, 'moved')
    assert.deepEqual(event.newAddress, address)
    assert.equal(bob.acceptIdentityEvent(event.id), true)
    assert.deepEqual(bob.pollIdentityEvents(), [])
  } finally {
    alice.close()
    bob.close()
  }
})
