[path] = System.argv()
Code.ensure_loaded!(Desk.Federation.Actor)
Code.ensure_loaded!(Desk.Federation.Wire)
config = path |> File.read!() |> :erlang.binary_to_term([:safe])
{:ok, actor} = Desk.Federation.Actor.start_link(config)
IO.puts("READY #{config.id}")
reference = Process.monitor(actor)

receive do
  {:DOWN, ^reference, _, _, reason} -> raise "actor stopped: #{inspect(reason)}"
end
