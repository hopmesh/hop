# A parts desk: a technician reserves a part from their van's stock list. Run this, then run
# orders_client.cr with the contact code it prints.
require "json"
require "hop-endpoint"

stock = {"belt-a42" => 5}
# Order id to answer: delivery is at least once, so a repeat must not reserve twice.
placed = {} of String => {part: String, qty: Int32, left: Int32}

server = Hop::Endpoint.new

server.on("parts/orders") do |req, reply|
  order = req.json
  id, part, qty = order["id"].as_s, order["part"].as_s, order["qty"].as_i
  unless placed.has_key?(id)
    left = stock.fetch(part, 0)
    next reply.call(409, {error: "only #{left} left"}) if qty > left
    stock[part] = left - qty
    placed[id] = {part: part, qty: qty, left: stock[part]}
  end
  reply.call(201, placed[id])
end

# Loopback only. Listen on "0.0.0.0" to take calls from other machines.
Hop::TcpBearer.listen(server, (ENV["PORT"]? || "9944").to_i, "127.0.0.1")
puts "contact code: #{server.contact_code}"
STDOUT.flush

sleep # the endpoint serves from its own fibers
