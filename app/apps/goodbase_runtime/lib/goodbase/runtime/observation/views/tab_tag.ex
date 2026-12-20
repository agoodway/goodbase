defmodule GoodBase.Runtime.Observation.Views.TabTag do
  @moduledoc """
  Converts the browser join and CLI selector to the same epoch-local lookup key.
  A match selects a view. It grants no access to that view or its events.
  """

  @doc "Reads only the reserved first-join parameter, discarding all other connect params."
  @spec from_connect_params(term(), binary()) :: {:ok, binary()} | :error
  def from_connect_params(%{"_gb_tab" => tag}, secret), do: digest(tag, secret)
  def from_connect_params(_, _), do: :error

  @doc "Validates a canonical unpadded 128-bit tag before it can enter a binding table."
  @spec digest(term(), binary()) :: {:ok, binary()} | :error
  def digest(tag, secret)
      when is_binary(tag) and byte_size(tag) == 22 and is_binary(secret) and
             byte_size(secret) >= 16 do
    with {:ok, <<_::128>> = bytes} <- Base.url_decode64(tag, padding: false),
         ^tag <- Base.url_encode64(bytes, padding: false) do
      {:ok, :crypto.mac(:hmac, :sha256, secret, ["gb.runtime.tab", 0, bytes])}
    else
      _ -> :error
    end
  end

  def digest(_, _), do: :error
end
