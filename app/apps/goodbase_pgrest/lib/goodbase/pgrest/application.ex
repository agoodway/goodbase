defmodule GoodBase.PgRest.Application do
  @moduledoc false

  use Application

  alias GoodBase.PgRest.{Config, Supervisor}

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([])
  end

  @impl true
  def stop(_state) do
    Config.clear!()
    :ok
  end
end
