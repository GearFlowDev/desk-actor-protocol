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

  test "priority cannot bypass cancellation ownership" do
    cluster_test(fn c ->
      {work, child} = C.submit(c, "desk-a", "worker", %{"op" => "hold"})
      C.wait_status(c, "desk-a", work, "work.accepted.v1")

      {cancel, _, _} =
        C.request(c, "worker", "work.cancel.requested.v1", %{
          "request" => child,
          "priority" => "urgent"
        })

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
end
