// Discovery: bind a human name to a Hop address using the domain's TLS cert (WebPKI)
// plus a self-certifying reachability record. The endpoint serves the signed record at
// /.well-known/hop over HTTPS; a client fetches it (TLS proves the domain), verifies the record's
// signature (proves the address signed this endpoint), then dials the WSS and the Noise handshake
// confirms the address. Every link is either WebPKI-anchored or self-certifying.
import https from 'node:https'
import { b58, tlsReachContactCode, verifyReach } from './ffi.mjs'

export const WELL_KNOWN_PATH = '/.well-known/hop'

// The JSON body an endpoint serves at /.well-known/hop. `publicUrl` is where it is reachable, e.g.
// "wss://myaddress.com/_hop"; the endpoint signs a reach record binding its address to it.
export function wellKnownBody(endpoint, publicUrl, ttlSecs = 3600) {
  const record = endpoint.signTlsReach(publicUrl, ttlSecs) // Buffer
  return JSON.stringify({
    address: b58(endpoint.legacyAddressBytes),
    endpoint: publicUrl,
    reach: record.toString('base64'),
  })
}

// Resolve a base HTTPS URL (e.g. "https://myaddress.com") to { address, addressBytes, wssUrl } by
// fetching + verifying its well-known. Throws if the record is missing, malformed, or fails
// verification. `fetchOpts` is passed to fetch (use { rejectUnauthorized:false } only for dev certs;
// see dialByName which threads it through).
export async function resolve(baseUrl, { fetch: fetchImpl } = {}) {
  const base = new URL(baseUrl)
  if (base.protocol !== 'https:' || !base.hostname || base.username || base.password) {
    throw new Error('discovery base URL must be an HTTPS origin without credentials')
  }
  const url = new URL(WELL_KNOWN_PATH, base)
  const res = fetchImpl
    ? await fetchImpl(url, { redirect: 'error' })
    : await new Promise((resolve, reject) => {
        const req = https.get(url, { rejectUnauthorized: true }, (response) => {
          const verifiedTls = response.socket.authorized
          const chunks = []
          response.on('data', (chunk) => chunks.push(chunk))
          response.on('error', reject)
          response.on('end', () => resolve({
            ok: response.statusCode === 200,
            status: response.statusCode,
            verifiedTls,
            json: async () => JSON.parse(Buffer.concat(chunks).toString('utf8')),
          }))
        })
        req.on('error', reject)
      })
  if (res.url) {
    const finalUrl = new URL(res.url)
    if (finalUrl.protocol !== 'https:' || finalUrl.origin !== url.origin) {
      throw new Error('well-known fetch changed origin')
    }
  }
  if (!res.ok) throw new Error(`well-known fetch failed: HTTP ${res.status} for ${url}`)
  const body = await res.json()
  if (!body.reach) throw new Error('well-known has no `reach` record')
  const record = Buffer.from(body.reach, 'base64')
  const info = verifyReach(record)
  if (!info) throw new Error('reach record failed verification (bad signature or expired)')
  if (body.address !== info.address) throw new Error('well-known address does not match reach record')
  const contactCode = !fetchImpl && res.verifiedTls ? tlsReachContactCode(record, info.addressBytes) : null
  return { address: info.address, addressBytes: info.addressBytes, wssUrl: info.endpoint, contactCode }
}
