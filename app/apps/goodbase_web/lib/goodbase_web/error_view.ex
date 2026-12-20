defmodule GoodBaseWeb.ErrorView do
  @moduledoc "Resolves error views from the same configuration as the endpoint."
  @doc "Returns the configured error view or its upstream default."
  @spec for_format(:html | :json) :: module()
  def for_format(format) do
    formats = GoodBaseWeb.Endpoint.config(:render_errors, [])[:formats] || []
    formats[format] || if(format == :json, do: GoodBaseWeb.ErrorJSON, else: GoodBaseWeb.ErrorHTML)
  end
end
