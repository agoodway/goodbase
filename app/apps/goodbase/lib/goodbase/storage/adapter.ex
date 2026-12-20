defmodule GoodBase.Storage.Adapter do
  @moduledoc """
  Waffle storage adapter (`@behaviour Waffle.Storage`) and low-level backend
  dispatcher for `GoodBase.Storage`.

  Dispatches to `Backends.S3`, `Backends.Local`, or `Backends.Memory` based on
  the resolved `GoodBase.Storage.Config` (or a file's recorded provider/bucket)
  and emits `[:goodbase, :storage, <op>, :start | :stop | :exception]` telemetry.
  """

  @behaviour Waffle.Storage

  alias GoodBase.Storage.{Backend, Config, StoredFile}
  alias GoodBase.Storage.Backends.{Local, Memory, S3}
  alias Waffle.Definition.Versioning

  ## Waffle.Storage callbacks

  @impl Waffle.Storage
  @doc "Stores a Waffle file version through the active resolved backend."
  @spec put(module(), atom(), {map(), term()}) ::
          {:ok, String.t()} | {:error, term()}
  def put(definition, version, {%Waffle.File{} = file, scope}) do
    config = config_for_scope(scope)
    key = object_key(definition, version, {file, scope}, config)
    headers = object_headers(definition, version, {file, scope})

    meta = telemetry_meta(:put, config, definition, scope)

    with {:ok, _result} <-
           span(:put, meta, fn -> put_waffle_file(config, key, file, headers) end) do
      {:ok, file.file_name}
    end
  end

  @impl Waffle.Storage
  @doc "Builds a URL for a stored Waffle file version."
  @spec url(module(), atom(), {map(), term()}, keyword()) :: String.t()
  def url(definition, version, file_and_scope, options \\ []) do
    {_file, scope} = file_and_scope
    config = config_for_scope(scope)
    key = object_key(definition, version, file_and_scope, config)
    signed? = Keyword.get(options, :signed, false)

    case build_object_url(config, key, signed?, options) do
      {:ok, url} -> url
      {:error, _reason} -> ""
    end
  end

  @impl Waffle.Storage
  @doc "Deletes a stored Waffle file version."
  @spec delete(module(), atom(), {map(), term()}) :: :ok | {:error, term()}
  def delete(definition, version, file_and_scope) do
    {_file, scope} = file_and_scope
    config = config_for_scope(scope)
    key = object_key(definition, version, file_and_scope, config)

    delete_key(config, key, telemetry_meta(:delete, config, definition, scope))
  end

  ## Direct backend operations used by GoodBase.Storage

  @doc "Stores binary bytes at `key` using `config`."
  @spec put_binary(Config.t(), String.t(), binary(), keyword(), map()) ::
          {:ok, map()} | {:error, term()}
  def put_binary(%Config{} = config, key, binary, opts \\ [], meta \\ %{}) do
    span(:put, base_meta(config, meta), fn ->
      do_put_binary(config, key, binary, opts)
    end)
  end

  defp do_put_binary(config, key, binary, opts) do
    case backend_for(config) do
      S3 -> S3.put_binary(config, key, binary, opts)
      Local -> Local.put_binary(config, key, binary, opts)
      Memory -> Memory.put_binary(config, key, binary, opts)
      mod -> mod.put(config, key, binary)
    end
  end

  @doc "Stores a local file at `key` using `config`."
  @spec put_file(Config.t(), String.t(), String.t(), keyword(), map()) ::
          {:ok, map()} | {:error, term()}
  def put_file(%Config{} = config, key, path, opts \\ [], meta \\ %{}) do
    span(:put, base_meta(config, meta), fn ->
      do_put_file(config, key, path, opts)
    end)
  end

  defp do_put_file(config, key, path, opts) do
    case backend_for(config) do
      S3 -> S3.put_file(config, key, path, opts)
      Local -> Local.put_file(config, key, path, opts)
      Memory -> Memory.put_file(config, key, path, opts)
      mod -> with {:ok, data} <- File.read(path), do: mod.put(config, key, data)
    end
  end

  @doc "Queries object metadata (`byte_size`, `content_type`, `etag`) at `key`."
  @spec head(Config.t(), String.t(), map()) :: {:ok, map()} | {:error, :not_found | term()}
  def head(%Config{} = config, key, meta \\ %{}) do
    span(:head, base_meta(config, meta), fn ->
      case backend_for(config) do
        S3 -> S3.head(config, key)
        Local -> Local.head(config, key)
        Memory -> Memory.head(config, key)
        mod -> Backend.metadata(mod, config, key)
      end
    end)
  end

  @doc "Deletes `key` from `config`'s backend."
  @spec delete_key(Config.t(), String.t(), map()) :: :ok | {:error, term()}
  def delete_key(%Config{} = config, key, meta \\ %{}) do
    span(:delete, base_meta(config, meta), fn ->
      case backend_for(config) do
        S3 -> S3.delete(config, key)
        Local -> Local.delete(config, key)
        Memory -> Memory.delete(config, key)
        mod -> mod.delete(config, key)
      end
    end)
  end

  @doc "Generates a presigned `PUT` URL for direct browser uploads on S3-compatible providers."
  @spec presigned_put(Config.t(), String.t(), keyword(), map()) ::
          {:ok, String.t()} | {:error, term()}
  def presigned_put(%Config{} = config, key, opts \\ [], meta \\ %{}) do
    span(:presign, base_meta(config, Map.put(meta, :method, :put)), fn ->
      case backend_for(config) do
        S3 -> S3.presigned_put(config, key, opts)
        mod when mod in [Local, Memory] -> {:error, :direct_upload_unsupported}
        mod -> mod.presign_put(config, key, opts)
      end
    end)
  end

  @doc "Generates a presigned `GET` URL on S3-compatible providers."
  @spec presigned_get(Config.t(), String.t(), keyword(), map()) ::
          {:ok, String.t()} | {:error, term()}
  def presigned_get(%Config{} = config, key, opts \\ [], meta \\ %{}) do
    span(:presign, base_meta(config, Map.put(meta, :method, :get)), fn ->
      case backend_for(config) do
        S3 -> S3.presigned_get(config, key, opts)
        mod when mod in [Local, Memory] -> {:error, :presign_unsupported}
        mod -> mod.presign_get(config, key, opts)
      end
    end)
  end

  @doc "Builds an unsigned public URL on S3-compatible providers."
  @spec public_url(Config.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def public_url(%Config{} = config, key) do
    case backend_for(config) do
      S3 -> S3.public_url(config, key)
      _other -> {:error, :public_url_unsupported}
    end
  end

  @doc "Checks backend connectivity / writability."
  @spec health_check(Config.t()) :: :ok | {:error, term()}
  def health_check(%Config{} = config) do
    case backend_for(config) do
      S3 -> S3.health_check(config)
      Local -> Local.health_check(config)
      Memory -> Memory.health_check(config)
      mod -> mod.test_connection(config)
    end
  end

  @doc "Resolves the full object key for a Waffle definition, version, and scope."
  @spec object_key(module(), atom(), {map(), term()}, Config.t()) :: String.t()
  def object_key(definition, version, {file, scope} = file_and_scope, %Config{} = config) do
    # When storing a managed StoredFile with an explicit original key, keep it exact.
    if version == :original and match?(%StoredFile{storage_key: k} when is_binary(k), scope) do
      scope.storage_key
    else
      resolved_name =
        if is_struct(file, Waffle.File) and version == :original do
          file.file_name
        else
          Versioning.resolve_file_name(definition, version, file_and_scope)
        end

      dir = definition.storage_dir(version, file_and_scope)

      [config.key_prefix, dir, resolved_name]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map(&String.trim(&1, "/"))
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("/")
    end
  end

  defp put_waffle_file(config, key, %Waffle.File{binary: binary}, headers)
       when is_binary(binary) do
    do_put_binary(config, key, binary, headers)
  end

  defp put_waffle_file(config, key, %Waffle.File{stream: stream}, headers)
       when not is_nil(stream) do
    case backend_for(config) do
      S3 -> S3.put_stream(config, key, stream, headers)
      _ -> do_put_binary(config, key, Enum.into(stream, <<>>), headers)
    end
  end

  defp put_waffle_file(config, key, %Waffle.File{path: path}, headers) when is_binary(path) do
    do_put_file(config, key, path, headers)
  end

  defp build_object_url(config, key, signed?, options) do
    cond do
      not Config.remote?(config) -> {:ok, "/" <> String.trim_leading(key, "/")}
      signed? or not Config.cloud_provider?(config) -> presigned_get(config, key, options)
      true -> public_url(config, key)
    end
  end

  defp object_headers(definition, version, {file, scope}) do
    headers =
      definition.s3_object_headers(version, {file, scope})
      |> ensure_keyword_list()

    headers =
      Keyword.put_new_lazy(headers, :content_type, fn ->
        MIME.from_path(file.file_name || "")
      end)

    acl = definition.acl(version, {file, scope})

    if is_atom(acl) and acl not in [nil, :none, :private] do
      Keyword.put_new(headers, :acl, acl)
    else
      headers
    end
  end

  defp ensure_keyword_list(list) when is_list(list), do: list
  defp ensure_keyword_list(map) when is_map(map), do: Map.to_list(map)
  defp ensure_keyword_list(_other), do: []

  defp config_for_scope(%StoredFile{storage_provider: provider, bucket: bucket})
       when is_binary(provider) do
    Config.resolve(provider: provider, bucket: bucket || "")
  end

  defp config_for_scope(_scope), do: Config.resolve()

  defp backend_for(%Config{provider: "memory"}), do: Memory
  defp backend_for(%Config{provider: "local"}), do: Local

  defp backend_for(%Config{} = config),
    do:
      if(Config.cloud_provider?(config),
        do: S3,
        else: Map.fetch!(Config.custom_backends(), config.provider)
      )

  defp telemetry_meta(_op, config, definition, scope) do
    base = %{
      provider: config.provider,
      uploader:
        if(function_exported?(definition, :key, 0),
          do: definition.key(),
          else: inspect(definition)
        )
    }

    case scope do
      %StoredFile{account_id: account_id} when is_binary(account_id) ->
        Map.put(base, :account_id, account_id)

      _other ->
        base
    end
  end

  defp base_meta(config, extra) do
    Map.merge(%{provider: config.provider}, extra)
  end

  defp span(op, metadata, fun) do
    :telemetry.span([:goodbase, :storage, op], metadata, fn ->
      result = fun.()
      outcome = if match?({:error, _}, result), do: :error, else: :ok
      {result, Map.put(metadata, :outcome, outcome)}
    end)
  end
end
