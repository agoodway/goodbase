defmodule GoodBase.Webhooks.Application do
  @moduledoc false

  use Application

  alias GoodBase.Webhooks.{Catalog, Supervisor}

  @impl true
  def start(_type, _args) do
    # :goodbase starts first (a dependency), so the repo and PgFlow are up.
    Catalog.validate!()
    Supervisor.start_link([])
  end
end
