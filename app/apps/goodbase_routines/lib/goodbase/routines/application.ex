defmodule GoodBase.Routines.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # :goodbase starts first (a dependency), so the repo and PgFlow are up.
    GoodBase.Routines.Supervisor.start_link([])
  end
end
