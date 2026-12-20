defmodule UserApp.Pools do
  @moduledoc false
  @behaviour GoodBase.Workloads.Source

  @impl true
  def workloads, do: [{:pools, :small}, {:pools, :large}]
end
