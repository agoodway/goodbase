defmodule GoodBase.Runtime.Providers.Web do
  @moduledoc "Local web supervisor and endpoint presence."
  @behaviour GoodBase.Runtime.Provider

  alias GoodBase.Runtime.Providers.Core

  @impl true
  def components, do: [%{key: "supervisor", metrics: %{}}, %{key: "endpoint", metrics: %{}}]

  @impl true
  def snapshot("supervisor", _), do: Core.presence(GoodBaseWeb.Supervisor)
  def snapshot("endpoint", _), do: Core.presence(GoodBaseWeb.Endpoint)
end
