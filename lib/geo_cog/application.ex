defmodule GeoCog.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # Owns the shared read-through cache ETS table.
      GeoCog.Cache
    ]

    opts = [strategy: :one_for_one, name: GeoCog.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
