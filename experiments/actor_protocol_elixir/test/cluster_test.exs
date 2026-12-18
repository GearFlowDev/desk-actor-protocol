defmodule Desk.ActorReference.ClusterTest do
  use ExUnit.Case, async: false
  alias Desk.ActorReference.Cluster, as: C
  alias Desk.Federation.Wire

  defp cluster_test(fun) do
    cluster = C.start()

    try do
      fun.(cluster)
    after
      C.stop(cluster)
    end
  end

  test "a desk tasks a worker and projects its computed result" do
    cluster_test(fn c ->
      {id, _} = C.submit(c, "desk-a", "worker", %{"op" => "sum", "values" => [4, 7, 9]})
      result = C.await(id, "task.completed.v1")
      assert result["body"]["result"]["result"] == 20
      assert result["body"]["result"]["executed_by"] == "worker"
      assert C.projection(c, "desk-a")["tasks"][id]["result"]["result"] == 20
    end)
  end

  test "desks and workers can task another desk through their own outboxes" do
    cluster_test(fn c ->
      for origin <- ["desk-a", "worker"] do
        {id, _} = C.submit(c, origin, "desk-b", %{"op" => "sum", "values" => [3, 8]})
        result = C.await(id, "task.completed.v1")
        assert result["body"]["result"]["result"] == 11
        assert result["body"]["node"] == "desk-b"
      end

      {id, _} = C.submit(c, "desk-a", "worker", %{"op" => "sha256", "text" => "abc"})

      assert C.await(id, "task.completed.v1")["body"]["result"]["result"] ==
               "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    end)
  end

  test "peer conversation remains responsive while work waits for its deadline" do
    cluster_test(fn c ->
      {work, _} = C.submit(c, "desk-a", "worker", %{"op" => "sum", "values" => [5, 6]}, 2_000)
      C.wait_status(c, "desk-a", work, "work.accepted.v1")

      {id, _, _} =
        C.request(c, "desk-b", "task.submit.requested.v1", %{
          "target" => "worker",
          "operation" => "conversation.requested.v1",
          "payload" => %{"text" => "hello peer"}
        })

      result = C.await(id, "task.completed.v1")
      assert result["body"]["result"]["text"] == "hello peer"
      assert C.projection(c, "desk-a")["tasks"][work]["status"] == "work.accepted.v1"
      assert C.await(work, "task.completed.v1")["body"]["result"]["result"] == 11
    end)
  end

  test "discovery uses the inbox and a client-only desk refuses execution" do
    cluster_test(fn c ->
      {lookup, _, _} = C.request(c, "directory", "directory.lookup.requested.v1")

      assert hd(C.await(lookup, "directory.lookup.completed.v1")["body"]["nodes"])["id"] ==
               "worker"

      {id, _} = C.submit(c, "worker", "desk-a", %{"op" => "sum", "values" => [1]})
      assert C.await(id, "task.failed.v1")["body"]["result"]["reason"] == "unsupported_type"
    end)
  end

  test "two real desks compete for one worker slot" do
    cluster_test(fn c ->
      {a, _} = C.submit(c, "desk-a", "worker", %{"op" => "hold"})
      {b, _} = C.submit(c, "desk-b", "worker", %{"op" => "sum", "values" => [1]})
      C.wait_status(c, "desk-a", a, "work.accepted.v1")
      assert C.await(b, "task.failed.v1")["body"]["result"]["reason"] == "busy"
    end)
  end

  test "failure returns through the requester and frees worker capacity" do
    cluster_test(fn c ->
      {bad, _} = C.submit(c, "desk-a", "worker", %{"op" => "sum", "values" => ["bad"]})
      assert C.await(bad, "task.failed.v1")["body"]["status"] == "work.failed.v1"
      {good, _} = C.submit(c, "desk-a", "worker", %{"op" => "sum", "values" => [1, 2]})
      assert C.await(good, "task.completed.v1")["body"]["result"]["result"] == 3
    end)
  end

  test "cancellation travels through the owning desk and frees the slot" do
    cluster_test(fn c ->
      {work, _} = C.submit(c, "desk-a", "worker", %{"op" => "hold"})
      C.wait_status(c, "desk-a", work, "work.accepted.v1")
      C.request(c, "desk-a", "task.cancel.requested.v1", %{"request" => work})
      C.await(work, "task.cancelled.v1")
      assert C.projection(c, "desk-a")["tasks"][work]["status"] == "work.cancelled.v1"
      {next, _} = C.submit(c, "desk-a", "worker", %{"op" => "sum", "values" => [9]})
      assert C.await(next, "task.completed.v1")["body"]["result"]["result"] == 9
    end)
  end

  test "only the owning desk can cancel work" do
    cluster_test(fn c ->
      {work, child} = C.submit(c, "desk-a", "worker", %{"op" => "hold"})
      C.wait_status(c, "desk-a", work, "work.accepted.v1")

      {cancel, _, _} = C.request(c, "worker", "work.cancel.requested.v1", %{"request" => child})

      assert C.await(cancel, "work.refused.v1")["body"]["reason"] == "not_owner_or_not_active"
      assert C.projection(c, "desk-a")["tasks"][work]["status"] == "work.accepted.v1"
    end)
  end

  test "worker restart during execution preserves one logical completion" do
    cluster_test(fn c ->
      {work, child} =
        C.submit(c, "desk-a", "worker", %{"op" => "sum", "values" => [10, 20]}, 2_000)

      C.wait_status(c, "desk-a", work, "work.accepted.v1")
      c = c |> C.kill_node("worker") |> C.start_node("worker")
      assert C.await(work, "task.completed.v1")["body"]["result"]["result"] == 30

      completed =
        C.projection(c, "desk-a")["events"]
        |> Enum.filter(fn event ->
          event["type"] == "work.completed.v1" and event["body"]["correlation_id"] == child
        end)

      assert length(completed) == 1
    end)
  end

  test "an offline requester receives its result after both nodes restart" do
    cluster_test(fn c ->
      {work, child} =
        C.submit(c, "desk-a", "worker", %{"op" => "sum", "values" => [20, 22]}, 1_500)

      C.wait_status(c, "desk-a", work, "work.accepted.v1")
      c = C.kill_node(c, "desk-a")
      assert C.wait_event(c, "worker", child, "work.completed.v1")["body"]["result"] == 42
      c = c |> C.kill_node("worker") |> C.start_node("worker")
      c = C.start_node(c, "desk-a")
      assert C.await(work, "task.completed.v1")["body"]["result"]["result"] == 42
      assert C.projection(c, "desk-a")["tasks"][work]["status"] == "work.completed.v1"
    end)
  end

  test "durable receipt deduplication survives restart and conflicts are refused" do
    cluster_test(fn c ->
      {id, receipt, envelope} =
        C.request(c, "worker", "work.requested.v1", %{"task" => %{"op" => "hold"}})

      assert receipt == %{"receipt" => id, "duplicate" => false}
      C.await(id, "work.accepted.v1")
      c = c |> C.kill_node("worker") |> C.start_node("worker")
      assert {:ok, %{"duplicate" => true}} = Wire.send_message(c.peers["worker"], envelope)
      {_, conflict, _} = C.request(c, "worker", "conversation.requested.v1", %{}, id)
      assert conflict["error"] == "id_conflict"
      {other, _, _} = C.request(c, "worker", "work.requested.v1")
      assert C.await(other, "work.refused.v1")["body"]["reason"] == "busy"
    end)
  end

  test "tampering is refused and invalid work cannot crash the actor" do
    cluster_test(fn c ->
      {_, wrong_key} = :crypto.generate_key(:eddsa, :ed25519)
      bad = Wire.envelope("probe", "worker", "work.requested.v1", %{}, wrong_key)

      assert {:ok, %{"error" => "invalid_or_unauthorized"}} =
               Wire.send_message(c.peers["worker"], bad)

      {id, _, _} = C.request(c, "worker", "work.requested.v1", %{"delay_ms" => "bad"})
      assert C.await(id, "work.refused.v1")["body"]["reason"] == "invalid_task_or_delay"
      {id, _, _} = C.request(c, "worker", "remote.state.requested.v1")
      assert C.await(id, "request.refused.v1")["body"]["reason"] == "unsupported_type"
      {work, _} = C.submit(c, "desk-a", "worker", %{"op" => "sum", "values" => [1]})
      assert C.await(work, "task.completed.v1")["body"]["result"]["result"] == 1
    end)
  end

  # Self-protection against hostile or broken peers.

  defp restart(c, name, changes) do
    c |> C.kill_node(name) |> C.configure(name, changes) |> C.start_node(name)
  end

  defp attempts(text, count \\ 0) do
    receive do
      {:attempt, ^text, _} -> attempts(text, count + 1)
    after
      0 -> count
    end
  end

  defp converse(c, node, text) do
    {id, _, _} = C.request(c, node, "conversation.requested.v1", %{"text" => text})
    C.await(id, "conversation.completed.v1")
  end

  test "a full inbox refuses without eviction and the sender retries later" do
    cluster_test(fn c ->
      c = restart(c, "worker", consume: false, inbox_limit: 4, sender_limit: 2)
      chat = "conversation.requested.v1"
      {first, receipt, envelope} = C.request(c, "worker", chat, %{"text" => "one"})
      assert receipt == %{"receipt" => first, "duplicate" => false}
      {second, _, _} = C.request(c, "worker", chat, %{"text" => "two"})
      # One sender cannot take more than its share of the inbox.
      {_, full, _} = C.request(c, "worker", chat, %{"text" => "three"})
      assert full == %{"error" => "inbox_full", "retry_after_ms" => 250}

      for text <- ["four", "five"] do
        {_, receipt, _} = C.request_as(c, "desk-b", "worker", chat, %{"text" => text})
        assert receipt["duplicate"] == false
      end

      {_, full, _} = C.request_as(c, "directory", "worker", chat, %{"text" => "six"})
      assert full["error"] == "inbox_full"
      # A retry of a stored message still gets its receipt while the inbox is full.
      assert {:ok, %{"receipt" => ^first, "duplicate" => true}} =
               Wire.send_message(c.peers["worker"], envelope)

      # Desk A's request is refused by the full worker; desk A keeps it and retries.
      {work, _} = C.submit(c, "desk-a", "worker", %{"op" => "sum", "values" => [2, 3]})
      restart(c, "worker", consume: true)
      assert C.await(work, "task.completed.v1")["body"]["result"]["result"] == 5
      C.await(first, "conversation.completed.v1")
      C.await(second, "conversation.completed.v1")
    end)
  end

  test "the receiver refuses an oversized frame before reading it and drops a stalled one" do
    cluster_test(fn c ->
      options = [:binary, active: false, packet: :raw]
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", c.peers["worker"].port, options)
      :ok = :gen_tcp.send(socket, <<100_000::32>>)
      assert {:ok, <<length::32, answer::binary>>} = :gen_tcp.recv(socket, 0, 2_000)
      assert byte_size(answer) == length
      assert Wire.decode(answer) == %{"error" => "message_too_large"}
      :gen_tcp.close(socket)

      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", c.peers["worker"].port, options)
      :ok = :gen_tcp.send(socket, <<100::32, "{">>)
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 3_000)
      :gen_tcp.close(socket)
      assert converse(c, "worker", "still here")["body"]["text"] == "still here"
    end)
  end

  test "an oversized reply becomes one small refusal instead of endless retries" do
    cluster_test(fn c ->
      big = String.duplicate("x", 40_000)

      for _ <- 1..2 do
        {id, _, _} =
          C.request(c, "desk-a", "task.submit.requested.v1", %{
            "target" => "desk-b",
            "operation" => "conversation.requested.v1",
            "payload" => %{"text" => big}
          })

        C.await(id, "task.completed.v1")
      end

      # The projection now exceeds the frame limit, so desk A refuses instead.
      {query, _, _} = C.request(c, "desk-a", "projection.requested.v1")
      refusal = C.await(query, "request.refused.v1")
      assert refusal["body"]["reason"] == "message_too_large"
      converse(c, "desk-a", "after")
      refute_received {:observed, %{"body" => %{"correlation_id" => ^query}}}
    end)
  end

  test "two senders can use the same message id without a conflict" do
    cluster_test(fn c ->
      chat = "conversation.requested.v1"
      {id, first, envelope} = C.request(c, "worker", chat, %{"text" => "probe"}, "shared")
      {^id, second, _} = C.request_as(c, "desk-b", "worker", chat, %{"text" => "desk"}, "shared")
      assert {first["duplicate"], second["duplicate"]} == {false, false}
      assert C.await(id, "conversation.completed.v1")["body"]["text"] == "probe"
      assert {:ok, %{"duplicate" => true}} = Wire.send_message(c.peers["worker"], envelope)
      {_, conflict, _} = C.request(c, "worker", chat, %{"text" => "changed"}, "shared")
      assert conflict == %{"error" => "id_conflict"}
    end)
  end

  test "a permanent delivery error stops retries and other messages still flow" do
    cluster_test(fn c ->
      c =
        C.replace_probe(c, fn message, _attempt ->
          if message["body"]["text"] == "reject me", do: %{"error" => "id_conflict"}
        end)

      {_, _, _} = C.request(c, "desk-a", "conversation.requested.v1", %{"text" => "reject me"})
      converse(c, "desk-a", "after")
      deadline = System.monotonic_time(:millisecond) + 5_000

      rejected =
        Stream.repeatedly(fn -> C.projection(c, "desk-a")["rejected"] end)
        |> Enum.find(&(&1 != [] or System.monotonic_time(:millisecond) > deadline))

      assert [%{"to" => "probe", "error" => "id_conflict"}] = rejected
      assert attempts("reject me") == 1
    end)
  end

  test "a transient delivery error backs off and then delivers" do
    cluster_test(fn c ->
      started = System.monotonic_time(:millisecond)

      c =
        C.replace_probe(c, fn message, _attempt ->
          busy = System.monotonic_time(:millisecond) - started < 1_200
          if message["body"]["text"] == "busy" and busy, do: %{"error" => "inbox_full"}
        end)

      converse(c, "desk-a", "busy")
      # A fixed 50 ms retry would make about 24 attempts in 1.2 s; backoff makes far fewer.
      assert attempts("busy") in 2..14
    end)
  end

  test "hostile delivery responses neither release the message nor stop delivery" do
    cluster_test(fn c ->
      answers = %{1 => "[]", 2 => %{"receipt" => "another-id"}, 3 => "not json", 4 => :close}

      c =
        C.replace_probe(c, fn message, attempt ->
          if message["body"]["text"] == "hostile", do: answers[attempt]
        end)

      converse(c, "desk-a", "hostile")
      assert attempts("hostile") == 5
      converse(c, "desk-a", "after")
    end)
  end

  test "a stored message whose handler raises is quarantined and the queue flows" do
    cluster_test(fn c ->
      # Fault injection: put a malformed request at the head of the stopped worker's inbox.
      c = C.kill_node(c, "worker")
      path = Path.join(c.root, "worker.state")
      data = Desk.Federation.Store.load(path)
      poison = %{"id" => "poison", "from" => "probe", "type" => "task.submit.requested.v1"}
      entry = %{message: Map.put(poison, "body", "not a map"), attempts: 0}
      Desk.Federation.Store.save(path, %{data | queue: [entry | data.queue]})
      c = C.start_node(c, "worker")
      assert C.await("poison", "request.refused.v1")["body"]["reason"] == "processing_failed"
      converse(c, "worker", "next")
      c = c |> C.kill_node("worker") |> C.start_node("worker")
      converse(c, "worker", "after restart")
      refute_received {:observed, %{"body" => %{"correlation_id" => "poison"}}}
    end)
  end

  test "a task that raises during execution fails once and the worker survives restart" do
    cluster_test(fn c ->
      overflow = %{"task" => %{"op" => "sum", "values" => [1.0e308, 1.0e308]}}
      {id, _, _} = C.request(c, "worker", "work.requested.v1", overflow)
      C.await(id, "work.accepted.v1")
      assert C.await(id, "work.failed.v1")["body"]["reason"] == "processing_failed"
      {work, _} = C.submit(c, "desk-a", "worker", %{"op" => "sum", "values" => [1, 2]})
      assert C.await(work, "task.completed.v1")["body"]["result"]["result"] == 3
      c = c |> C.kill_node("worker") |> C.start_node("worker")
      converse(c, "worker", "after restart")

      refute_received {:observed,
                       %{"type" => "work.failed.v1", "body" => %{"correlation_id" => ^id}}}
    end)
  end
end
