defmodule GoodBase.Storage.Backend do
  @moduledoc """
  Object storage for a custom provider. Keys and bucket come from the stored
  file. Return object metadata from head/2 to avoid reading the entire body
  during confirmation. Private downloads use presign_get/3.
  """
  alias GoodBase.Storage.Config

  @type result(value) :: {:ok, value} | {:error, term()}
  @callback put(Config.t(), String.t(), binary()) :: result(map())
  @callback get(Config.t(), String.t()) :: result(binary())
  @callback delete(Config.t(), String.t()) :: :ok | {:error, term()}
  @callback presign_put(Config.t(), String.t(), keyword()) :: result(String.t())
  @callback presign_get(Config.t(), String.t(), keyword()) :: result(String.t())
  @callback test_connection(Config.t()) :: :ok | {:error, term()}
  @callback head(Config.t(), String.t()) :: result(map())
  @optional_callbacks head: 2

  @doc "Checks provider names and all required callbacks at boot."
  @spec validate!() :: :ok
  def validate! do
    Enum.each(Config.custom_backends(), &validate_backend!/1)
  end

  defp validate_backend!({key, mod}) do
    required =
      __MODULE__.behaviour_info(:callbacks) -- __MODULE__.behaviour_info(:optional_callbacks)

    unless is_binary(key) and key != "" and key not in Config.builtin_providers() and
             is_atom(mod) and Code.ensure_loaded?(mod) and
             Enum.all?(required, fn {f, a} -> function_exported?(mod, f, a) end) do
      raise ArgumentError, "invalid storage backend #{inspect(key)}: #{inspect(mod)}"
    end
  end

  @doc "Gets confirmation metadata, falling back to a full object read."
  @spec metadata(module(), Config.t(), String.t()) :: result(map())
  def metadata(mod, cfg, key) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :head, 2) do
      mod.head(cfg, key)
    else
      with {:ok, body} <- mod.get(cfg, key) do
        {:ok, %{byte_size: byte_size(body), content_type: nil, etag: nil}}
      end
    end
  end
end
