# The technician's side: reserve two belts, then four more.
#   ruby examples/orders_client.rb <contact code> [host] [port]
require "hop"
require "hop/tcp_bearer"

code, host, port = ARGV
abort "usage: ruby examples/orders_client.rb <contact code> [host] [port]" unless code

client = Hop::Endpoint.new
Hop::TcpBearer.dial(client, host || "localhost", Integer(port || "9944"))

[["van-7-1", 2], ["van-7-2", 4]].each do |id, qty|
  res = client.request(code, "parts/orders", "reserve", { id: id, part: "belt-a42", qty: qty })
  answer = res.json
  puts "#{res.status} #{answer["error"] || "reserved #{answer["qty"]} x #{answer["part"]}, #{answer["left"]} left"}"
end
client.close
