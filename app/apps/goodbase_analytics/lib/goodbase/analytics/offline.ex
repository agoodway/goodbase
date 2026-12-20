defmodule GoodBase.Analytics.Offline do
  @moduledoc "UAInspector downloader for installations with pre-provisioned local data."

  @doc "Rejects all remote reads without starting an HTTP client."
  @spec read_remote(binary()) :: {:error, :offline}
  def read_remote(_location), do: {:error, :offline}
end
