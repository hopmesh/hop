# frozen_string_literal: true

# Discovery: bind a name to a Hop address using the domain's TLS cert (WebPKI) plus a
# self-certifying reachability record served at /.well-known/hop. See docs/endpoint-sdk.md.
require "json"
require "base64"
require "net/http"
require "uri"
require "openssl"
require "hop/ffi"

module Hop
  module Discovery
    WELL_KNOWN_PATH = "/.well-known/hop"

    def self.well_known_body(endpoint, public_url, ttl_secs = 3600)
      record = endpoint.sign_tls_reach(public_url, ttl_secs)
      JSON.generate({ "address" => Hop::FFI.to_b58(endpoint.legacy_address_bytes), "endpoint" => public_url, "reach" => Base64.strict_encode64(record) })
    end

    # Fetch + verify base_url's well-known. Returns {address:, address_bytes:, wss_url:}. Raises on a
    # missing/malformed/unverified record.
    def self.resolve(base_url, insecure_tls: false)
      uri = URI.parse(base_url)
      raise "discovery base URL must be an HTTPS origin without credentials" unless uri.scheme == "https" && uri.host && !uri.userinfo
      http = Net::HTTP.new(uri.host, uri.port || 443)
      http.use_ssl = true
      http.verify_mode = insecure_tls ? OpenSSL::SSL::VERIFY_NONE : OpenSSL::SSL::VERIFY_PEER
      res = http.get(WELL_KNOWN_PATH)
      raise "well-known fetch failed: HTTP #{res.code}" unless res.code.to_i == 200

      body = JSON.parse(res.body)
      record = Base64.strict_decode64(body["reach"])
      now = Time.now.to_i
      info = Hop::FFI.verify_reach(record, now)
      raise "reach record failed verification (bad signature or expired)" unless info
      raise "well-known address does not match reach record" unless body["address"] == Hop::FFI.to_b58(info[:address])

      code = insecure_tls ? nil : Hop::FFI.tls_reach_contact_code(record, info[:address], now)
      { address: Hop::FFI.to_b58(info[:address]), address_bytes: info[:address], wss_url: info[:endpoint], contact_code: code }
    end
  end
end
