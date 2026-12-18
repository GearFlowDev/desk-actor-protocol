defmodule Desk.Federation.Actor do
  use GenServer
  alias Desk.Federation.{Store, Wire}

  @moduledoc """
  Reference actor with a durable inbox, outbox and task projection.

  Peer operations enter only through signed inbox messages. There is no public
  state inspection or work-control API. Timers and delivery jobs are private OTP
  implementation details. A directory, desk and worker use this same actor type.
  """

  # Failed processing attempts before an inbox entry or a task is given up.
  @max_attempts 3
  # Delivery errors that retrying cannot fix.
  @permanent ["id_conflict", "invalid_or_unauthorized", "message_too_large"]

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
      # Outbox id => {failed attempts, next monotonic ms}. Kept in memory only.
      retry: %{},
      deliver_timer: nil,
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

  # The dedupe key is {sender, id}. The digest covers the signed payload.
  defp receive_message(message, envelope, state) do
    %{"id" => id, "from" => from} = message
    key = {from, id}
    digest = :crypto.hash(:sha256, envelope["payload"])
    queue = state.data.queue

    case Map.get(state.data.inbox, key) do
      ^digest ->
        {:reply, %{"receipt" => id, "duplicate" => true}, state}

      nil ->
        mine = Enum.count(queue, &(&1.message["from"] == from))

        # A full inbox stores nothing and evicts nothing; the sender retries later.
        if length(queue) >= Map.get(state.config, :inbox_limit, 1_000) or
             mine >= Map.get(state.config, :sender_limit, 250) do
          {:reply, %{"error" => "inbox_full", "retry_after_ms" => 250}, state}
        else
          data = %{
            state.data
            | inbox: Map.put(state.data.inbox, key, digest),
              queue: queue ++ [%{message: message, attempts: 0}]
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
  def handle_info(:consume, %{config: %{consume: false}} = state), do: {:noreply, state}
  def handle_info(:consume, %{data: %{queue: []}} = state), do: {:noreply, state}

  def handle_info(:consume, state) do
    [entry | rest] = state.data.queue
    entry = %{entry | attempts: entry.attempts + 1}
    # Count the attempt durably first, so a crash during processing also counts.
    state = persist(state, %{state.data | queue: [entry | rest]})

    data =
      with true <- entry.attempts <= @max_attempts,
           {:ok, data} <-
             guarded(fn -> react(entry.message, %{state.data | queue: rest}, state.config) end) do
        data
      else
        _ when entry.attempts < @max_attempts -> state.data
        _ -> quarantine(state.data, entry, rest, state.config)
      end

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
          {:noreply, execute(state)}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:deliver, state) do
    now = System.monotonic_time(:millisecond)

    {flights, wake} =
      Enum.reduce(state.data.outbox, {state.flights, nil}, fn {id, message}, {flights, wake} ->
        # Monotonic time can be negative, so a message with no failure uses `now`.
        {_, next_at} = Map.get(state.retry, id, {0, now})

        cond do
          MapSet.member?(flights, id) ->
            {flights, wake}

          next_at > now ->
            {flights, min(wake || next_at, next_at)}

          true ->
            actor = self()
            peer = state.config.peers[message.target]

            spawn(fn ->
              result =
                try do
                  Wire.send_message(peer, message.envelope)
                catch
                  kind, reason -> {:error, {kind, reason}}
                end

              send(actor, {:delivered, id, result})
            end)

            {MapSet.put(flights, id), wake}
        end
      end)

    if state.deliver_timer, do: Process.cancel_timer(state.deliver_timer)
    timer = if wake, do: Process.send_after(self(), :deliver, max(0, wake - now))
    {:noreply, %{state | flights: flights, deliver_timer: timer}}
  end

  def handle_info({:delivered, id, result}, state) do
    state = %{state | flights: MapSet.delete(state.flights, id)}
    outgoing = state.data.outbox[id]

    case {outgoing, delivery_outcome(id, result)} do
      {nil, _} ->
        {:noreply, state}

      {_, :delivered} ->
        data = %{state.data | outbox: Map.delete(state.data.outbox, id)}
        {:noreply, persist(%{state | retry: Map.delete(state.retry, id)}, data)}

      {_, {:rejected, error}} ->
        # A permanent error: stop retrying and keep a short record of the rejection.
        record = %{"id" => id, "to" => outgoing.target, "error" => error}

        data = %{
          state.data
          | outbox: Map.delete(state.data.outbox, id),
            rejected: Enum.take([record | state.data.rejected], 50)
        }

        {:noreply, persist(%{state | retry: Map.delete(state.retry, id)}, data)}

      {_, :retry} ->
        {attempts, _} = Map.get(state.retry, id, {0, 0})
        next_at = System.monotonic_time(:millisecond) + backoff(attempts + 1, state.config)
        send(self(), :deliver)
        {:noreply, %{state | retry: Map.put(state.retry, id, {attempts + 1, next_at})}}
    end
  end

  # Only a well-formed receipt for exactly this id, read from the connection to the
  # expected peer, releases an outbox entry. Receipts are not signed.
  defp delivery_outcome(id, {:ok, %{"receipt" => id} = receipt}) do
    if is_boolean(Map.get(receipt, "duplicate", false)), do: :delivered, else: :retry
  end

  defp delivery_outcome(_id, {:ok, %{"error" => error}}) when error in @permanent,
    do: {:rejected, error}

  defp delivery_outcome(_id, {:error, :unknown_peer}), do: {:rejected, "unknown_peer"}
  defp delivery_outcome(_id, _), do: :retry

  # Capped exponential backoff with jitter: half to all of the capped delay.
  defp backoff(attempts, config) do
    base = Map.get(config, :retry_base_ms, 250)
    delay = min(Map.get(config, :retry_cap_ms, 30_000), base * Integer.pow(2, attempts - 1))
    div(delay, 2) + :rand.uniform(div(delay, 2) + 1) - 1
  end

  defp guarded(fun) do
    {:ok, fun.()}
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # A quarantined entry leaves the queue but keeps its dedupe digest. A request gets
  # one processing_failed refusal; a reply, event or refusal gets no answer.
  defp quarantine(data, entry, rest, config) do
    message = entry.message
    key = {message["from"], message["id"]}
    data = %{data | queue: rest, quarantine: Map.put(data.quarantine, key, message)}

    with type when is_binary(type) <- message["type"],
         true <- String.ends_with?(type, ".requested.v1"),
         {:ok, refused} <-
           guarded(fn ->
             reply(
               data,
               message,
               "request.refused.v1",
               %{"reason" => "processing_failed"},
               config
             )
           end) do
      refused
    else
      _ -> data
    end
  end

  defp execute(state) do
    active = state.data.active
    attempts = Map.get(active, :attempts, 0) + 1
    # Count the attempt durably first, so a task that crashes the node is given up.
    state = persist(state, %{state.data | active: Map.put(active, :attempts, attempts)})
    data = %{state.data | active: nil}
    failed = %{"reason" => "processing_failed"}

    result =
      if attempts <= @max_attempts do
        guarded(fn ->
          {type, body} = compute(active.task, state.config.id)
          reply(data, active.message, type, body, state.config)
        end)
      end

    data =
      case result do
        {:ok, data} -> data
        _ -> reply(data, active.message, "work.failed.v1", failed, state.config)
      end

    send(self(), :deliver)
    persist(state, data)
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

  # An envelope that does not fit in one frame never enters the outbox.
  defp emit(data, target, type, body, config) do
    id = Wire.id()
    envelope = Wire.envelope(config.id, target, type, body, config.key, id)

    if Wire.fits?(envelope) do
      outgoing = %{target: target, envelope: envelope}
      {:ok, %{data | outbox: Map.put(data.outbox, id, outgoing)}, id}
    else
      {:error, :too_large}
    end
  end

  defp reply(data, message, type, body, config) do
    correlation = message["id"]

    case emit(data, message["from"], type, Map.put(body, "correlation_id", correlation), config) do
      {:ok, data, id} ->
        if String.starts_with?(type, "work.") do
          fact = Wire.decode(data.outbox[id].envelope["payload"])
          %{data | events: Enum.take(data.events ++ [fact], -200)}
        else
          data
        end

      {:error, :too_large} ->
        # The reply cannot cross the wire. Send a small refusal instead.
        refusal = %{"reason" => "message_too_large", "correlation_id" => correlation}
        {:ok, data, _} = emit(data, message["from"], "request.refused.v1", refusal, config)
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
        case emit(data, target, operation, payload, config) do
          {:ok, data, child} ->
            pending = Map.put(data.pending, child, %{message: message, target: target})
            submitted = %{"child" => child, "target" => target}
            reply(%{data | pending: pending}, message, "task.submitted.v1", submitted, config)

          {:error, :too_large} ->
            reply(data, message, "task.refused.v1", %{"reason" => "message_too_large"}, config)
        end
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
        {:ok, data, id} =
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
      %{"events" => data.events, "tasks" => data.tasks, "rejected" => data.rejected},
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
