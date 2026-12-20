defmodule GoodBase.Storage.Backends.Local do
  @moduledoc """
  Local filesystem storage backend with strict path-traversal containment under
  `config.local_root`.
  """

  alias GoodBase.Storage.Config

  @doc "Writes `binary` to `key` under `config.local_root`."
  @spec put_binary(Config.t(), String.t(), binary(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def put_binary(%Config{} = config, key, binary, opts \\ []) when is_binary(binary) do
    with {:ok, path} <- safe_path(config, key),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, binary) do
      etag = :crypto.hash(:md5, binary) |> Base.encode16(case: :lower)

      {:ok,
       %{
         byte_size: byte_size(binary),
         content_type: Keyword.get(opts, :content_type, "application/octet-stream"),
         etag: etag
       }}
    end
  end

  @doc "Copies `source_path` to `key` under `config.local_root`."
  @spec put_file(Config.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def put_file(%Config{} = config, key, source_path, opts \\ []) do
    with {:ok, path} <- safe_path(config, key),
         :ok <- File.mkdir_p(Path.dirname(path)),
         {:ok, _bytes} <- File.copy(source_path, path),
         {:ok, %File.Stat{size: size}} <- File.stat(path) do
      {:ok,
       %{
         byte_size: size,
         content_type: Keyword.get(opts, :content_type, "application/octet-stream"),
         etag: nil
       }}
    end
  end

  @doc "Returns object metadata for `key` if present on disk."
  @spec head(Config.t(), String.t()) :: {:ok, map()} | {:error, :not_found | term()}
  def head(%Config{} = config, key) do
    with {:ok, path} <- safe_path(config, key) do
      case File.stat(path) do
        {:ok, %File.Stat{type: :regular, size: size}} ->
          {:ok, %{byte_size: size, content_type: MIME.from_path(path), etag: nil}}

        {:error, :enoent} ->
          {:error, :not_found}

        {:error, reason} ->
          {:error, reason}

        {:ok, _other} ->
          {:error, :not_found}
      end
    end
  end

  @doc "Resolves the absolute filesystem path for `key` when it exists under `config.local_root`."
  @spec resolve_existing_path(Config.t(), String.t()) ::
          {:ok, String.t()} | {:error, :not_found | :invalid_key}
  def resolve_existing_path(%Config{} = config, key) do
    with {:ok, path} <- safe_path(config, key) do
      if File.regular?(path), do: {:ok, path}, else: {:error, :not_found}
    end
  end

  @doc "Removes `key` from disk (idempotent when missing)."
  @spec delete(Config.t(), String.t()) :: :ok | {:error, term()}
  def delete(%Config{} = config, key) do
    case safe_path(config, key) do
      {:ok, path} ->
        case File.rm(path) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Verifies that `config.local_root` can be created and written to."
  @spec health_check(Config.t()) :: :ok | {:error, term()}
  def health_check(%Config{local_root: root}) when is_binary(root) and root != "" do
    probe = Path.join(root, ".goodbase-healthcheck-#{System.unique_integer([:positive])}")

    with :ok <- File.mkdir_p(root),
         :ok <- File.write(probe, "ok") do
      _ = File.rm(probe)
      :ok
    end
  end

  def health_check(_config), do: {:error, :missing_local_root}

  @doc "Validates and resolves `key` inside `config.local_root`, preventing path traversal."
  @spec safe_path(Config.t(), String.t()) :: {:ok, String.t()} | {:error, :invalid_key}
  def safe_path(%Config{local_root: root}, key)
      when is_binary(root) and root != "" and is_binary(key) and key != "" do
    expanded_root = Path.expand(root)
    clean_key = String.trim_leading(key, "/")
    expanded = Path.expand(clean_key, expanded_root)

    if String.starts_with?(expanded, expanded_root <> "/") do
      {:ok, expanded}
    else
      {:error, :invalid_key}
    end
  end

  def safe_path(_config, _key), do: {:error, :invalid_key}
end
