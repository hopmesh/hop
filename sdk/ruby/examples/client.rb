# frozen_string_literal: true

# Calls a self-hosted Hop endpoint over TCP using the contact code server.rb printed.
#   ruby examples/client.rb <contact-code> [host] [port]
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "json"
require "hop"

contact_code = ARGV[0]
unless contact_code
  warn "usage: ruby examples/client.rb <contact-code> [host] [port]"
  exit(2)
end
host = ARGV[1] || "localhost"
port = (ARGV[2] || "9944").to_i

client = Hop::Endpoint.new
address = client.learn_contact_code(contact_code)
Hop::TcpBearer.dial(client, host, port)

begin
  status, body = client.request(address, "acme/orders", "create", JSON.generate({ item: "widget", qty: 3 }))
  puts "<- #{status} #{body}"
rescue StandardError => e
  warn "request failed: #{e.message}"
  exit(1)
ensure
  client.close
end
