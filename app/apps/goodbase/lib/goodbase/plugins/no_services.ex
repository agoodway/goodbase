defmodule GoodBase.Plugins.NoServices do
  @moduledoc "Default policy for a package requesting no host services."
  @behaviour GoodBase.Plugins.Adapter
  @impl true
  def services, do: []
  @impl true
  def call(_, _, _, _), do: {:error, :unavailable}
end
