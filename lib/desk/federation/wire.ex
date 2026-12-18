defmodule Desk.Federation.Wire do
  @moduledoc """
  Experimental inbox transport: bounded JSON frames over loopback TCP.

  Each connection carries one signed envelope and one durable receipt. This is an
  experiment profile, not a final protocol encoding. OTP 28 supplies JSON support.
  """
  @limit 65_536

  def encode(value), do: value |> :json.encode() |> IO.iodata_to_binary()
  def decode(value), do: :json.decode(value)
  def id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  def envelope(from, to, type, body, key, id \\ id()) do
    payload =
      encode(%{
        "protocol" => "desk.actor/0-elixir",
        "id" => id,
        "from" => from,
        "to" => to,
        "type" => type,
        "body" => body
      })

    %{"payload" => payload, "signature" => sign(payload, key)}
  end

  def verify(%{"payload" => payload, "signature" => signature}, config)
      when is_binary(payload) and is_binary(signature) do
    message = decode(payload)

    with %{
           "from" => from,
           "to" => to,
           "protocol" => "desk.actor/0-elixir",
           "id" => id,
           "type" => type,
           "body" => body
         } <- message,
         true <- is_binary(id) and byte_size(id) > 0 and is_binary(type) and is_map(body),
         true <- to == config.id,
         %{public_key: key} <- Map.get(config.peers, from),
         {:ok, signature} <- Base.decode16(signature, case: :lower),
         true <- :crypto.verify(:eddsa, :none, payload, signature, [key, :ed25519]) do
      {:ok, message}
    else
      _ -> {:error, "invalid_or_unauthorized"}
    end
  rescue
    _ -> {:error, "invalid_or_unauthorized"}
  end

  def verify(_, _), do: {:error, "invalid_or_unauthorized"}

  @doc "True when the encoded envelope fits in one frame."
  def fits?(envelope), do: byte_size(encode(envelope)) <= @limit

  def send_message(%{port: port}, envelope) do
    with {:ok, socket} <- :gen_tcp.connect(~c"127.0.0.1", port, socket_options(), 300) do
      try do
        with :ok <- :gen_tcp.send(socket, encode(envelope)),
             {:ok, response} <- :gen_tcp.recv(socket, 0, 500) do
          {:ok, decode(response)}
        end
      after
        :gen_tcp.close(socket)
      end
    end
  rescue
    error -> {:error, error}
  end

  def send_message(_, _), do: {:error, :unknown_peer}

  def listen(port),
    do: :gen_tcp.listen(port, socket_options() ++ [ip: {127, 0, 0, 1}, reuseaddr: true])

  def accept(listener, actor) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        worker =
          spawn(fn ->
            receive do
              {:socket, socket} -> serve(socket, actor)
            end
          end)

        :ok = :gen_tcp.controlling_process(socket, worker)
        send(worker, {:socket, socket})
        accept(listener, actor)

      {:error, :closed} ->
        :ok
    end
  end

  # The server reads the 4-byte length itself, so it can refuse an oversized frame
  # before it reads the body. The whole body must arrive within the read timeout.
  defp serve(socket, actor) do
    try do
      :ok = :inet.setopts(socket, packet: :raw)

      case :gen_tcp.recv(socket, 4, 1_000) do
        {:ok, <<length::32>>} when length > @limit ->
          respond(socket, %{"error" => "message_too_large"})

        {:ok, <<length::32>>} when length > 0 ->
          with {:ok, bytes} <- :gen_tcp.recv(socket, length, 1_000) do
            respond(socket, GenServer.call(actor, {:inbox, decode(bytes)}, 5_000))
          end

        _ ->
          :ok
      end
    rescue
      _ -> :ok
    after
      :gen_tcp.close(socket)
    end
  end

  defp respond(socket, value) do
    bytes = encode(value)
    :gen_tcp.send(socket, <<byte_size(bytes)::32, bytes::binary>>)
  end

  defp socket_options, do: [:binary, active: false, packet: 4, packet_size: @limit]

  defp sign(payload, key),
    do: Base.encode16(:crypto.sign(:eddsa, :none, payload, [key, :ed25519]), case: :lower)
end
