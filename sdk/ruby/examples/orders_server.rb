# A parts desk: technicians reserve parts from their van's stock list, even from a basement with no
# signal. Run this, then give orders_client.rb the contact code it prints.
require "hop"
require "hop/tcp_bearer"

stock = { "belt-a42" => 5 }
placed = {} # order id -> answer, so a repeat is not reserved twice
server = Hop::Endpoint.new

server.on("parts/orders") do |req, reply|
  id, part, qty = req.json.values_at("id", "part", "qty")
  unless placed.key?(id)
    left = stock.fetch(part, 0)
    next reply.call(409, { error: "only #{left} left" }) if qty > left

    stock[part] = left - qty
    placed[id] = { part: part, qty: qty, left: stock[part] }
  end
  reply.call(201, placed[id])
end

Hop::TcpBearer.listen(server, Integer(ENV.fetch("PORT", "9944")))
puts "contact code: #{server.contact_code}"
$stdout.flush
sleep
