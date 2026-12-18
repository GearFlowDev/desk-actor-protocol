defmodule Desk.Federation.Actor do
  use GenServer
  alias Desk.Federation.{Store, Wire}

  @moduledoc """
  Reference actor with a durable inbox, outbox and task projection.

  Peer operations enter only through signed inbox messages. There is no public
  state inspection or work-control API. Timers and delivery jobs are private OTP
  implementation details. A directory, desk and worker use this same actor type.
  """

  def start_link(config), do: GenServer.start_link(__MODULE__, config)

  @impl true
  def init(config) do
    {:ok, listener} = Wire.listen(config.port)
    actor = self()
    acceptor = spawn_link(fn -> Wire.accept(listener, actor) end)

    state = %{
      config: config,
      data: Store.load(config.path),
      listener: listener,
      acceptor: acceptor,
      flights: MapSet.new(),
      timer: nil
    }

    send(self(), :consume)
    send(self(), :deliver)
    {:ok, schedule(state)}
  end

  @impl true
  def handle_call({:inbox, envelope}, _from, state) do
    case Wire.verify(envelope, state.config) do
      {:ok, message} -> receive_message(message, envelope, state)
      {:error, reason} -> {:reply, %{"error" => reason}, state}
    end
  end

  defp receive_message(message, envelope, state) do
    id = message["id"]
    digest = :crypto.hash(:sha256, Wire.encode(envelope))

    case Map.get(state.data.inbox, id) do
      ^digest ->
        {:reply, %{"receipt" => id, "duplicate" => true}, state}

      nil ->
        if length(state.data.queue) >= Map.get(state.config, :inbox_limit, 1_000) do
          {:reply, %{"error" => "inbox_full", "retry_after_ms" => 50}, state}
        else
          data = %{
            state.data
            | inbox: Map.put(state.data.inbox, id, digest),
              queue: state.data.queue ++ [message]
          }

          state = persist(state, data)
          send(self(), :consume)
          {:reply, %{"receipt" => id, "duplicate" => false}, state}
        end

      _ ->
        {:reply, %{"error" => "id_conflict"}, state}
    end
  end

  @impl true
  def handle_info(:consume, %{data: %{queue: []}} = state), do: {:noreply, state}

  def handle_info(:consume, state) do
    [message | rest] = state.data.queue
    data = react(message, %{state.data | queue: rest}, state.config)
    state = persist(state, data) |> schedule()
    send(self(), :consume)
    send(self(), :deliver)
    {:noreply, state}
  end

  def handle_info(:execute, state) do
    state = %{state | timer: nil}

    case state.data.active do
      nil ->
        {:noreply, state}

      %{due: due} when due > 0 ->
        if due > System.system_time(:millisecond) do
          {:noreply, schedule(state)}
        else
          active = state.data.active
          {type, body} = compute(active.task, state.config.id)
          data = reply(%{state.data | active: nil}, active.message, type, body, state.config)
          send(self(), :deliver)
          {:noreply, persist(state, data)}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:deliver, state) do
    flights =
      Enum.reduce(state.data.outbox, state.flights, fn {id, message}, flights ->
        if MapSet.member?(flights, id) do
          flights
        else
          actor = self()
          peer = state.config.peers[message.target]

          spawn(fn ->
            result = Wire.send_message(peer, message.envelope)
            send(actor, {:delivered, id, result})
          end)

          MapSet.put(flights, id)
        end
      end)

    {:noreply, %{state | flights: flights}}
  end

  def handle_info({:delivered, id, result}, state) do
    state = %{state | flights: MapSet.delete(state.flights, id)}

    case result do
      {:ok, %{"receipt" => ^id}} ->
        {:noreply, persist(state, %{state.data | outbox: Map.delete(state.data.outbox, id)})}

      _ ->
        Process.send_after(self(), :deliver, 50)
        {:noreply, state}
    end
  end

  @impl true
  def terminate(_, state), do: :gen_tcp.close(state.listener)

  defp persist(state, data), do: %{state | data: Store.save(state.config.path, data)}

  defp schedule(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    timer =
      case state.data.active do
        %{due: due} when due > 0 ->
          Process.send_after(self(), :execute, max(0, due - System.system_time(:millisecond)))

        _ ->
          nil
      end

    %{state | timer: timer}
  end

  defp emit(data, target, type, body, config) do
    id = Wire.id()

    outgoing = %{
      target: target,
      envelope: Wire.envelope(config.id, target, type, body, config.key, id)
    }

    {%{data | outbox: Map.put(data.outbox, id, outgoing)}, id}
  end

  defp reply(data, message, type, body, config) do
    {data, id} =
      emit(data, message["from"], type, Map.put(body, "correlation_id", message["id"]), config)

    if String.starts_with?(type, "work.") do
      fact = Wire.decode(data.outbox[id].envelope["payload"])
      %{data | events: Enum.take(data.events ++ [fact], -200)}
    else
      data
    end
  end

  defp react(%{"type" => "directory.lookup.requested.v1"} = message, data, config) do
    reply(
      data,
      message,
      "directory.lookup.completed.v1",
      %{"nodes" => Map.get(config, :directory, [])},
      config
    )
  end

  defp react(%{"type" => "conversation.requested.v1", "body" => body} = message, data, config) do
    reply(
      data,
      message,
      "conversation.completed.v1",
      %{"text" => body["text"], "node" => config.id},
      config
    )
  end

  defp react(%{"type" => "task.submit.requested.v1", "body" => body} = message, data, config) do
    target = body["target"]
    operation = Map.get(body, "operation", "work.requested.v1")
    payload = Map.get(body, "payload", %{})

    cond do
      not Map.has_key?(config.peers, target) or target == config.id ->
        reply(data, message, "task.refused.v1", %{"reason" => "unknown_target"}, config)

      operation not in ["work.requested.v1", "conversation.requested.v1"] or not is_map(payload) ->
        reply(
          data,
          message,
          "task.refused.v1",
          %{"reason" => "invalid_operation_or_payload"},
          config
        )

      true ->
        {data, child} = emit(data, target, operation, payload, config)

        data = %{
          data
          | pending: Map.put(data.pending, child, %{message: message, target: target})
        }

        reply(data, message, "task.submitted.v1", %{"child" => child, "target" => target}, config)
    end
  end

  defp react(%{"type" => "task.cancel.requested.v1", "body" => body} = message, data, config) do
    original =
      Enum.find(data.pending, fn {_id, item} ->
        item.message["id"] == body["request"] and item.message["from"] == message["from"]
      end)

    case original do
      nil ->
        reply(data, message, "task.refused.v1", %{"reason" => "not_owner_or_not_pending"}, config)

      {child, item} ->
        {data, id} =
          emit(data, item.target, "work.cancel.requested.v1", %{"request" => child}, config)

        %{
          data
          | pending:
              Map.put(data.pending, id, %{message: message, target: item.target, cancels: child})
        }
    end
  end

  defp react(%{"type" => "work.requested.v1", "body" => body} = message, data, config) do
    delay = Map.get(body, "delay_ms", 0)
    task = Map.get(body, "task", %{"op" => "hold"})

    cond do
      not Map.get(config, :executor, false) ->
        reply(data, message, "work.refused.v1", %{"reason" => "unsupported_type"}, config)

      data.active != nil ->
        reply(data, message, "work.refused.v1", %{"reason" => "busy"}, config)

      not is_integer(delay) or delay < 0 or delay > 10_000 or not is_map(task) ->
        reply(data, message, "work.refused.v1", %{"reason" => "invalid_task_or_delay"}, config)

      true ->
        due = if task["op"] == "hold", do: 0, else: System.system_time(:millisecond) + delay
        data = %{data | active: %{message: message, task: task, due: due}}
        reply(data, message, "work.accepted.v1", %{"request" => message["id"]}, config)
    end
  end

  defp react(%{"type" => "work.cancel.requested.v1", "body" => body} = message, data, config) do
    request = body["request"]
    sender = message["from"]

    case data.active do
      %{message: %{"id" => ^request, "from" => ^sender}} ->
        reply(
          %{data | active: nil},
          message,
          "work.cancelled.v1",
          %{"request" => request},
          config
        )

      _ ->
        reply(data, message, "work.refused.v1", %{"reason" => "not_owner_or_not_active"}, config)
    end
  end

  defp react(%{"type" => "projection.requested.v1"} = message, data, config) do
    reply(
      data,
      message,
      "projection.published.v1",
      %{"events" => data.events, "tasks" => data.tasks},
      config
    )
  end

  defp react(message, data, config) do
    if Enum.any?(
         [
           ".completed.v1",
           ".accepted.v1",
           ".refused.v1",
           ".cancelled.v1",
           ".failed.v1",
           ".submitted.v1",
           ".published.v1"
         ],
         &String.ends_with?(message["type"], &1)
       ) do
      data = %{data | events: Enum.take(data.events ++ [message], -200)}
      project(message, data, config)
    else
      reply(data, message, "request.refused.v1", %{"reason" => "unsupported_type"}, config)
    end
  end

  defp project(message, data, config) do
    child = message["body"]["correlation_id"]
    sender = message["from"]

    case data.pending[child] do
      %{target: ^sender} = pending ->
        target = sender
        type = message["type"]
        parent = pending.message

        task = %{
          "child" => child,
          "node" => target,
          "status" => type,
          "result" => message["body"]
        }

        data = %{data | tasks: Map.put(data.tasks, parent["id"], task)}

        if type == "work.accepted.v1" do
          data
        else
          outcome =
            cond do
              String.ends_with?(type, ".completed.v1") -> "task.completed.v1"
              type == "work.cancelled.v1" -> "task.cancelled.v1"
              true -> "task.failed.v1"
            end

          data = reply(data, parent, outcome, task, config)

          data =
            if type == "work.cancelled.v1" and Map.has_key?(pending, :cancels) do
              case data.pending[pending.cancels] do
                nil ->
                  data

                original ->
                  cancelled = %{"child" => pending.cancels, "node" => target, "status" => type}

                  data = %{
                    data
                    | tasks: Map.put(data.tasks, original.message["id"], cancelled),
                      pending: Map.delete(data.pending, pending.cancels)
                  }

                  reply(data, original.message, "task.cancelled.v1", cancelled, config)
              end
            else
              data
            end

          %{data | pending: Map.delete(data.pending, child)}
        end

      _ ->
        data
    end
  end

  defp compute(%{"op" => "sum", "values" => values}, node) when is_list(values) do
    if Enum.all?(values, &is_number/1) do
      {"work.completed.v1", %{"result" => Enum.sum(values), "executed_by" => node}}
    else
      {"work.failed.v1", %{"reason" => "sum requires numbers"}}
    end
  end

  defp compute(%{"op" => "sha256", "text" => text}, node) when is_binary(text) do
    {"work.completed.v1",
     %{
       "result" => Base.encode16(:crypto.hash(:sha256, text), case: :lower),
       "executed_by" => node
     }}
  end

  defp compute(_, _), do: {"work.failed.v1", %{"reason" => "unsupported task"}}
end
