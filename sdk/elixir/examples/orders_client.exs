# The parts desk client. Run orders_server.exs first and pass the contact code it prints.
#   mise exec -- mix run examples/orders_client.exs <contact code> [host] [port]
alias Hop.{Endpoint, TcpBearer}

{code, host, port} =
  case System.argv() do
    [code | rest] ->
      {code, Enum.at(rest, 0, "localhost"), String.to_integer(Enum.at(rest, 1, "9944"))}

    [] ->
      IO.puts(:stderr, "usage: mix run examples/orders_client.exs <contact code> [host] [port]")
      System.halt(2)
  end

{:ok, client} = Endpoint.start_link()
{:ok, _} = TcpBearer.dial(client, host, port)

for {id, qty} <- [{"van-7-1", 2}, {"van-7-2", 4}] do
  order = %{id: id, part: "belt-a42", qty: qty}
  {:ok, status, body} = Endpoint.request(client, code, "parts/orders", "reserve", order)

  case Jason.decode!(body) do
    %{"error" => error} ->
      IO.puts("#{status} #{error}")

    %{"part" => part, "qty" => reserved, "left" => left} ->
      IO.puts("#{status} reserved #{reserved} x #{part}, #{left} left")
  end
end

Endpoint.close(client)
