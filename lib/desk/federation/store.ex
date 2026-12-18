defmodule Desk.Federation.Store do
  @moduledoc "Private, atomic snapshots for the small reference cluster."

  def load(path) do
    case File.read(path) do
      {:ok, bytes} ->
        :erlang.binary_to_term(bytes, [:safe])

      {:error, :enoent} ->
        %{inbox: %{}, queue: [], outbox: %{}, events: [], tasks: %{}, pending: %{}, active: nil}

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
