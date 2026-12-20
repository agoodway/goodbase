defmodule GoodBase.Issues.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    GoodBase.Issues.Supervisor.start_link([])
  end
end
