# Changelog

Notable changes, generated from [conventional commits](https://www.conventionalcommits.org) by
git-cliff. Do not edit by hand.
## Unreleased

### Features
- cross-platform React Native client SDK (@hop-mesh/react-native) (26ac050)
- `node.on(service, handler)` replies with what the handler returns, `node.request()` resolves with the
  reply or rejects with `HopTimeoutError`, `reply(status, body)` sets another status, and
  `node.reply(message, body)` answers a message
- a failing handler is tried three times and then answers 500; once a handler is registered, a service
  nobody handles answers 404

