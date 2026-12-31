# Changelog

`hop_endpoint` is released together with Hop, under the same version number. Each section below
links to the notes for that release. `tools/release/set-version.py` adds the section when the
version changes; pub.dev's validator requires the version being published to be named here.

## 0.2.0

Release notes: https://github.com/hopmesh/hop/releases/tag/v0.2.0

## Unreleased

Breaking:

- A handler takes one argument and returns the reply: `(req) => ...` in place of
  `(req, reply)`. A body is a 200, `HopResponse(status, body)` or `HopResponse.json(status, value)`
  sets the status, nothing is a 204. `HopReply`, `HopRequest.accept` and `HopRequest.reject` are
  removed.

Changed:

- `request` takes a contact code as well as an address, and `args` may be a JSON value.
- A timeout throws `HopTimeoutException` (a `TimeoutException`) carrying the `requestId`.
- A handler that keeps throwing gets 3 attempts, then the caller gets 500 `the handler failed`.
- A request for an unregistered service is answered 404 `no such service` after 2 s.
- The `server` and `client` examples are replaced by the parts desk, `orders_server` and
  `orders_client`.

## 0.1.0

Release notes: https://github.com/hopmesh/hop/releases/tag/v0.1.0

## 0.0.7

Release notes: https://github.com/hopmesh/hop/releases/tag/v0.0.7

## 0.0.6

Release notes: https://github.com/hopmesh/hop/releases/tag/v0.0.6

## 0.0.5

Release notes: https://github.com/hopmesh/hop/releases/tag/v0.0.5

## 0.0.4

Release notes: https://github.com/hopmesh/hop/releases/tag/v0.0.4
