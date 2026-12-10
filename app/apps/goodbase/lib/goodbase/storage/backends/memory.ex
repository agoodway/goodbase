defmodule GoodBase.Storage.Backends.Memory do
  @moduledoc """
  In-memory storage backend backed by `GoodBase.Storage.MemoryStore`.
  Used by default in tests so suites never touch disk or external networks.
  """

  alias GoodBase.Storage.{Config, MemoryStore}

  @doc "Stores `binary` at `key` with metadata."
  @spec put_binary(Config.t(), String.t(), binary(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def put_binary(_config, key, binary, opts \\ []) when is_binary(binary) do
    etag = :crypto.hash(:md5, binary) |> Base.encode16(case: :lower)
    content_type = Keyword.get(opts, :content_type, "application/octet-stream")

    meta = %{
      byte_size: byte_size(binary),
      content_type: content_type,
      etag: etag
    }

    :ok = MemoryStore.put(key, binary, meta)
    {:ok, meta}
  end

  @doc "Reads the file at `path` and stores its contents at `key`."
  @spec put_file(Config.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def put_file(config, key, path, opts \\ []) do
    case File.read(path) do
      {:ok, binary} -> put_binary(config, key, binary, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Reads `{:ok, binary, meta}` for `key`."
  @spec get(Config.t(), String.t()) :: {:ok, binary(), map()} | {:error, :not_found}
  def get(_config, key), do: MemoryStore.get(key)

  @doc "Returns object metadata for `key`."
  @spec head(Config.t(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def head(_config, key) do
    case MemoryStore.get(key) do
      {:ok, _binary, meta} -> {:ok, meta}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  @doc "Deletes `key` from memory."
  @spec delete(Config.t(), String.t()) :: :ok
  def delete(_config, key), do: MemoryStore.delete(key)

  @doc "Checks that the memory store is available."
  @spec health_check(Config.t()) :: :ok
  def health_check(_config), do: :ok
end
