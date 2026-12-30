# The parts desk server: a technician reserves a part from their van's stock list.
#   PORT=9944 mise exec -- mix run examples/orders_server.exs
alias Hop.{Endpoint, Request, TcpBearer}

{:ok, desk} = Agent.start_link(fn -> %{stock: %{"belt-a42" => 5}, placed: %{}} end)
{:ok, server} = Endpoint.start_link()

Endpoint.on(server, "parts/orders", fn %Request{} = req, reply ->
  %{"id" => id, "part" => part, "qty" => qty} = Jason.decode!(req.args)

  # Delivery is at least once, so a repeated order id gets the first answer back.
  {status, answer} =
    Agent.get_and_update(desk, fn %{stock: stock, placed: placed} = state ->
      left = Map.get(stock, part, 0)

      cond do
        receipt = placed[id] ->
          {{201, receipt}, state}

        qty > left ->
          {{409, %{error: "only #{left} left"}}, state}

        true ->
          receipt = %{part: part, qty: qty, left: left - qty}
          state = %{stock: %{stock | part => left - qty}, placed: Map.put(placed, id, receipt)}
          {{201, receipt}, state}
      end
    end)

  reply.(status, answer)
end)

{:ok, _} = TcpBearer.listen(server, String.to_integer(System.get_env("PORT", "9944")))
IO.puts("contact code: #{Endpoint.contact_code(server)}")
Process.sleep(:infinity)
