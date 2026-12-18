defmodule Desk.ActorReference.Cluster do
  @moduledoc "OS-process harness. Lifecycle control belongs to the harness, not peers."
  alias Desk.Federation.Wire

  def start do
    root = Path.join(System.tmp_dir!(), "desk-actors-" <> Wire.id())
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    names = ["probe", "directory", "desk-a", "desk-b", "worker"]
    keys = Map.new(names, &{&1, :crypto.generate_key(:eddsa, :ed25519)})
    {_, probe_key} = keys["probe"]

    listeners =
      Enum.map(names, fn _ ->
        {:ok, socket} = Wire.listen(0)
        socket
      end)

    peers =
      Enum.zip(names, listeners)
      |> Map.new(fn {name, listener} ->
        {:ok, {_, port}} = :inet.sockname(listener)
        {public, _} = keys[name]
        {name, %{port: port, public_key: public}}
      end)

    [probe_listener | others] = listeners
    Enum.each(others, &:gen_tcp.close/1)
    owner = self()
    probe_config = %{id: "probe", peers: peers}

    probe = start_probe(probe_listener, owner, probe_config, nil)
    # The harness holds every test key, so a test can sign as any configured peer.
    signers = Map.new(keys, fn {name, {_, private}} -> {name, private} end)

    cluster = %{
      root: root,
      peers: peers,
      key: probe_key,
      keys: signers,
      probe: probe,
      nodes: %{}
    }

    Process.put({__MODULE__, root}, cluster)

    try do
      Enum.reduce(tl(names), cluster, fn name, cluster ->
        {_, private_key} = keys[name]

        config = %{
          id: name,
          port: peers[name].port,
          key: private_key,
          peers: peers,
          path: Path.join(root, name <> ".state"),
          executor: name in ["desk-b", "worker"],
          retry_base_ms: 20,
          retry_cap_ms: 300,
          directory: [
            %{"id" => "worker", "port" => peers["worker"].port},
            %{"id" => "desk-b", "port" => peers["desk-b"].port}
          ]
        }

        File.write!(Path.join(root, name <> ".config"), :erlang.term_to_binary(config))
        File.chmod!(Path.join(root, name <> ".config"), 0o600)
        start_node(cluster, name)
      end)
    rescue
      error ->
        stop(cluster)
        reraise error, __STACKTRACE__
    end
  end

  def start_node(cluster, name) do
    executable = System.find_executable("elixir")

    args = [
      "--erl",
      "+S 2:2 +SDcpu 1 +SDio 1",
      "-pa",
      Application.app_dir(:desk_actor_reference, "ebin"),
      Path.expand("../runner.exs", __DIR__),
      Path.join(cluster.root, name <> ".config")
    ]

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: args
      ])

    cluster = put_in(cluster.nodes[name], port)
    Process.put({__MODULE__, cluster.root}, cluster)
    await_ready(port, "")
    cluster
  end

  def kill_node(cluster, name) do
    port = cluster.nodes[name]

    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> System.cmd("kill", ["-KILL", Integer.to_string(pid)])
      nil -> :ok
    end

    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      5_000 -> raise "node did not stop"
    end

    cluster = %{cluster | nodes: Map.delete(cluster.nodes, name)}
    Process.put({__MODULE__, cluster.root}, cluster)
    cluster
  end

  def stop(cluster) do
    cluster = Process.delete({__MODULE__, cluster.root}) || cluster

    Enum.each(cluster.nodes, fn {_name, port} ->
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> System.cmd("kill", ["-KILL", Integer.to_string(pid)])
        nil -> :ok
      end
    end)

    Enum.each(cluster.nodes, fn {_name, port} ->
      receive do
        {^port, {:exit_status, _}} -> :ok
      after
        2_000 -> :ok
      end
    end)

    Process.exit(cluster.probe, :kill)
    File.rm_rf!(cluster.root)
    :ok
  end

  def request(cluster, target, type, body \\ %{}, id \\ Wire.id()) do
    request_as(cluster, "probe", target, type, body, id)
  end

  @doc "Send a message signed with another peer's test key. Replies go to that peer."
  def request_as(cluster, sender, target, type, body \\ %{}, id \\ Wire.id()) do
    envelope = Wire.envelope(sender, target, type, body, cluster.keys[sender], id)
    {:ok, receipt} = Wire.send_message(cluster.peers[target], envelope)
    {id, receipt, envelope}
  end

  @doc "Harness control: change a stopped node's local config before it starts again."
  def configure(cluster, name, changes) do
    path = Path.join(cluster.root, name <> ".config")
    config = path |> File.read!() |> :erlang.binary_to_term([:safe])
    File.write!(path, :erlang.term_to_binary(Map.merge(config, Map.new(changes))))
    cluster
  end

  @doc """
  Replace the probe with one whose answers come from `responder.(message, attempt)`.
  A nil answer gives the normal receipt and reports the message as observed. Any
  other map or binary is sent back as the answer instead. Every delivery attempt is
  reported to the test process as `{:attempt, text, count}`.
  """
  def replace_probe(cluster, responder) do
    reference = Process.monitor(cluster.probe)
    Process.exit(cluster.probe, :kill)

    receive do
      {:DOWN, ^reference, _, _, _} -> :ok
    end

    {:ok, listener} = Wire.listen(cluster.peers["probe"].port)
    probe = start_probe(listener, self(), %{id: "probe", peers: cluster.peers}, responder)
    cluster = %{cluster | probe: probe}
    Process.put({__MODULE__, cluster.root}, cluster)
    cluster
  end

  def submit(cluster, origin, target, task, delay \\ 0) do
    {id, _, _} =
      request(cluster, origin, "task.submit.requested.v1", %{
        "target" => target,
        "payload" => %{"task" => task, "delay_ms" => delay}
      })

    submitted = await(id, "task.submitted.v1")
    {id, submitted["body"]["child"]}
  end

  def await(id, type, timeout \\ 5_000) do
    receive do
      {:observed, %{"body" => %{"correlation_id" => ^id}, "type" => ^type} = message} -> message
    after
      timeout -> raise "no #{type} for #{id}"
    end
  end

  def projection(cluster, node) do
    {id, _, _} = request(cluster, node, "projection.requested.v1")
    await(id, "projection.published.v1")["body"]
  end

  def wait_status(cluster, node, task, status, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 5_000
    projection = projection(cluster, node)

    if get_in(projection, ["tasks", task, "status"]) == status do
      projection
    else
      if System.monotonic_time(:millisecond) >= deadline,
        do: raise("task did not reach #{status}")

      wait_status(cluster, node, task, status, deadline)
    end
  end

  def wait_event(cluster, node, correlation, type, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 5_000
    events = projection(cluster, node)["events"]

    case Enum.find(events, &(&1["type"] == type and &1["body"]["correlation_id"] == correlation)) do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: raise("event not published: #{type}")

        wait_event(cluster, node, correlation, type, deadline)

      event ->
        event
    end
  end

  defp await_ready(port, output) do
    receive do
      {^port, {:data, bytes}} ->
        output = output <> bytes
        if String.contains?(output, "READY "), do: :ok, else: await_ready(port, output)

      {^port, {:exit_status, status}} ->
        raise "node exited #{status}: #{output}"
    after
      10_000 ->
        raise "node failed to start: #{output}"
    end
  end

  defp start_probe(listener, owner, config, responder) do
    probe =
      spawn(fn ->
        receive do
          {:listen, listener} -> collect(listener, owner, config, responder, %{})
        end
      end)

    :ok = :gen_tcp.controlling_process(listener, probe)
    send(probe, {:listen, listener})
    probe
  end

  defp collect(listener, owner, config, responder, counts) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        counts =
          with {:ok, bytes} <- :gen_tcp.recv(socket, 0, 1_000),
               {:ok, message} <- Wire.verify(Wire.decode(bytes), config) do
            text = message["body"]["text"]
            counts = Map.update(counts, text, 1, &(&1 + 1))
            answer = if responder, do: responder.(message, counts[text])
            if responder, do: send(owner, {:attempt, text, counts[text]})

            case answer do
              nil ->
                send(owner, {:observed, message})
                :gen_tcp.send(socket, Wire.encode(%{"receipt" => message["id"]}))

              :close ->
                :ok

              bytes when is_binary(bytes) ->
                :gen_tcp.send(socket, bytes)

              value ->
                :gen_tcp.send(socket, Wire.encode(value))
            end

            counts
          else
            _ -> counts
          end

        :gen_tcp.close(socket)
        collect(listener, owner, config, responder, counts)

      {:error, :closed} ->
        :ok
    end
  end
end
