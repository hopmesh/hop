# Reserves parts at the desk orders_server.cr runs.
#   orders_client <contact code> [host] [port]
require "json"
require "hop-endpoint"

code = ARGV[0]? || abort "usage: orders_client <contact code> [host] [port]"
host = ARGV[1]? || "localhost"
port = (ARGV[2]? || "9944").to_i

client = Hop::Endpoint.new
Hop::TcpBearer.dial(client, host, port)

[{"van-7-1", 2}, {"van-7-2", 4}].each do |id, qty|
  status, body = client.request(code, "parts/orders", "reserve", {id: id, part: "belt-a42", qty: qty})
  answer = JSON.parse(String.new(body))
  if error = answer["error"]?
    puts "#{status} #{error}"
  else
    puts "#{status} reserved #{answer["qty"]} x #{answer["part"]}, #{answer["left"]} left"
  end
end

client.close
