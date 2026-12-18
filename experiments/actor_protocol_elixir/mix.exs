defmodule Desk.ActorReference.MixProject do
  use Mix.Project

  def project do
    [
      app: :desk_actor_reference,
      version: "0.1.0",
      elixir: "~> 1.19",
      elixirc_paths: ["lib", Path.expand("../../lib/desk/federation", __DIR__)],
      deps: []
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]
end
