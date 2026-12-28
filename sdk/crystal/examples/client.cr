# Calls a self-hosted Hop endpoint over TCP using the contact code server.cr printed.
#   crystal run examples/client.cr -- <contact-code> [host] [port]
require "json"
require "../src/hop"

contact_code = ARGV[0]?
unless contact_code
  STDERR.puts "usage: crystal run examples/client.cr -- <contact-code> [host] [port]"
  exit(2)
end
host = ARGV[1]? || "localhost"
port = (ARGV[2]? || "9944").to_i

client = Hop::Endpoint.new
address = client.learn_contact_code(contact_code)
Hop::TcpBearer.dial(client, host, port)

begin
  status, body = client.request(address, "acme/orders", "create", {item: "widget", qty: 3}.to_json)
  puts "<- #{status} #{String.new(body)}"
rescue ex
  STDERR.puts "request failed: #{ex.message}"
  exit(1)
ensure
  client.close
end
