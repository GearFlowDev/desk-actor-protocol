defmodule Desk.Federation.Store do
  @moduledoc "Private, atomic snapshots for the small reference cluster."

  # inbox: {from, id} => digest of every message ever stored, for deduplication.
  # queue: unprocessed entries, %{message: map, attempts: count}, in arrival order.
  # quarantine: {from, id} => message that failed processing too often.
  # rejected: recent outbox messages that got a permanent delivery error.
  @empty %{
    inbox: %{},
    queue: [],
    quarantine: %{},
    outbox: %{},
    rejected: [],
    events: [],
    tasks: %{},
    pending: %{},
    active: nil
  }

  def load(path) do
    case File.read(path) do
      {:ok, bytes} ->
        Map.merge(@empty, :erlang.binary_to_term(bytes, [:safe]))

      {:error, :enoent} ->
        @empty

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: path
    end
  end

  def save(path, state) do
    File.mkdir_p!(Path.dirname(path))
    temporary = path <> ".next"
    :ok = File.write(temporary, :erlang.term_to_binary(state), [:binary, :sync])
    :ok = File.chmod(temporary, 0o600)
    :ok = File.rename(temporary, path)
    state
  end
end
