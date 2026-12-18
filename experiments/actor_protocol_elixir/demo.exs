alias Desk.ActorReference.Cluster, as: C

cluster = C.start()

try do
  IO.puts("Started four separate BEAM processes: directory, desk-a, desk-b, worker")
  {lookup, _, _} = C.request(cluster, "directory", "directory.lookup.requested.v1")

  IO.puts(
    "Discovery: " <> inspect(C.await(lookup, "directory.lookup.completed.v1")["body"]["nodes"])
  )

  for {origin, target} <- [{"desk-a", "worker"}, {"desk-a", "desk-b"}, {"worker", "desk-b"}] do
    {task, _} = C.submit(cluster, origin, target, %{"op" => "sum", "values" => [4, 7, 9]})
    reply = C.await(task, "task.completed.v1")
    IO.puts("#{origin} -> #{target} -> #{origin}: result=#{reply["body"]["result"]["result"]}")
  end

  {task, _} = C.submit(cluster, "desk-a", "worker", %{"op" => "sha256", "text" => "abc"}, 2_000)
  C.wait_status(cluster, "desk-a", task, "work.accepted.v1")
  IO.puts("Killed worker after acceptance; restarting from its private durable state")
  cluster = cluster |> C.kill_node("worker") |> C.start_node("worker")
  reply = C.await(task, "task.completed.v1")
  IO.puts("Recovered result: #{reply["body"]["result"]["result"]}")
  IO.puts("Requester projection: " <> inspect(C.projection(cluster, "desk-a")["tasks"][task]))
after
  C.stop(cluster)
end
