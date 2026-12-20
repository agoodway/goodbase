defmodule GoodBase.Storage.Config do
  @moduledoc """
  Resolves runtime storage configuration by combining non-secret App Settings
  (`GoodBase.Settings.Sources.Storage`) with environment-only credentials from
  `Application.get_env(:goodbase, GoodBase.Storage, [])`.
  """

  alias GoodBase.Settings

  @cloud_providers ~w(s3 r2 tigris custom)
  @all_providers ~w(memory local s3 r2 tigris custom)

  defstruct enabled: true,
            provider: "local",
            direct_uploads: true,
            bucket: "",
            region: "auto",
            endpoint: "",
            public_url: "",
            key_prefix: "",
            path_style: false,
            max_file_size_mb: 25,
            signed_url_ttl_seconds: 300,
            upload_url_ttl_seconds: 300,
            pending_ttl_hours: 24,
            deleted_retention_days: 7,
            access_key_id: nil,
            secret_access_key: nil,
            security_token: nil,
            r2_account_id: nil,
            local_root: nil,
            acl: nil

  @type t :: %__MODULE__{
          enabled: boolean(),
          provider: String.t(),
          direct_uploads: boolean(),
          bucket: String.t(),
          region: String.t(),
          endpoint: String.t(),
          public_url: String.t(),
          key_prefix: String.t(),
          path_style: boolean(),
          max_file_size_mb: pos_integer(),
          signed_url_ttl_seconds: pos_integer(),
          upload_url_ttl_seconds: pos_integer(),
          pending_ttl_hours: pos_integer(),
          deleted_retention_days: non_neg_integer(),
          access_key_id: String.t() | nil,
          secret_access_key: String.t() | nil,
          security_token: String.t() | nil,
          r2_account_id: String.t() | nil,
          local_root: String.t(),
          acl: atom() | nil
        }

  @doc """
  Resolves the active storage configuration. Pass keyword `overrides` (such as
  `provider:` or `bucket:`) to target the backend that holds an existing file.
  """
  @spec resolve(keyword()) :: t()
  def resolve(overrides \\ []) do
    env = Application.get_env(:goodbase, GoodBase.Storage, [])

    provider =
      Keyword.get_lazy(overrides, :provider, fn ->
        resolve_provider(env)
      end)

    bucket =
      Keyword.get_lazy(overrides, :bucket, fn ->
        Settings.get("storage:bucket")
      end) || ""

    %__MODULE__{
      enabled: Keyword.get_lazy(overrides, :enabled, fn -> Settings.get("storage:enabled") end),
      provider: provider,
      direct_uploads:
        Keyword.get_lazy(overrides, :direct_uploads, fn ->
          Settings.get("storage:direct_uploads")
        end),
      bucket: bucket,
      region: Keyword.get_lazy(overrides, :region, fn -> Settings.get("storage:region") end),
      endpoint:
        Keyword.get_lazy(overrides, :endpoint, fn -> Settings.get("storage:endpoint") end),
      public_url:
        Keyword.get_lazy(overrides, :public_url, fn -> Settings.get("storage:public_url") end),
      key_prefix:
        Keyword.get_lazy(overrides, :key_prefix, fn -> Settings.get("storage:key_prefix") end),
      path_style:
        Keyword.get_lazy(overrides, :path_style, fn -> Settings.get("storage:path_style") end),
      max_file_size_mb:
        Keyword.get_lazy(overrides, :max_file_size_mb, fn ->
          Settings.get("storage:max_file_size_mb")
        end),
      signed_url_ttl_seconds:
        Keyword.get_lazy(overrides, :signed_url_ttl_seconds, fn ->
          Settings.get("storage:signed_url_ttl_seconds")
        end),
      upload_url_ttl_seconds:
        Keyword.get_lazy(overrides, :upload_url_ttl_seconds, fn ->
          Settings.get("storage:upload_url_ttl_seconds")
        end),
      pending_ttl_hours:
        Keyword.get_lazy(overrides, :pending_ttl_hours, fn ->
          Settings.get("storage:pending_ttl_hours")
        end),
      deleted_retention_days:
        Keyword.get_lazy(overrides, :deleted_retention_days, fn ->
          Settings.get("storage:deleted_retention_days")
        end),
      access_key_id: Keyword.get(overrides, :access_key_id, Keyword.get(env, :access_key_id)),
      secret_access_key:
        Keyword.get(overrides, :secret_access_key, Keyword.get(env, :secret_access_key)),
      security_token: Keyword.get(overrides, :security_token, Keyword.get(env, :security_token)),
      r2_account_id: Keyword.get(overrides, :r2_account_id, Keyword.get(env, :r2_account_id)),
      local_root:
        Keyword.get_lazy(overrides, :local_root, fn ->
          Keyword.get(env, :local_root) || default_local_root()
        end),
      acl: Keyword.get(overrides, :acl, Keyword.get(env, :acl))
    }
  end

  @doc "Returns `true` when `provider` is an S3-compatible cloud provider."
  @spec cloud_provider?(String.t() | t()) :: boolean()
  def cloud_provider?(%__MODULE__{provider: provider}), do: provider in @cloud_providers
  def cloud_provider?(provider) when is_binary(provider), do: provider in @cloud_providers
  def cloud_provider?(_other), do: false

  @doc "Lists all recognized provider identifiers."
  @spec providers() :: [String.t()]
  def providers, do: @all_providers ++ Map.keys(custom_backends())

  @doc false
  @spec builtin_providers() :: [String.t()]
  def builtin_providers, do: @all_providers

  @doc "Provider modules configured by the application."
  @spec custom_backends() :: %{String.t() => module()}
  def custom_backends,
    do: Application.get_env(:goodbase, GoodBase.Storage, []) |> Keyword.get(:custom_backends, %{})

  @doc "Whether the provider handles direct uploads via signed URLs."
  @spec remote?(t()) :: boolean()
  def remote?(config),
    do: cloud_provider?(config) or Map.has_key?(custom_backends(), config.provider)

  @doc "Whether S3 requests should use path-style URLs (`host/bucket/key`)."
  @spec path_style?(t()) :: boolean()
  def path_style?(%__MODULE__{path_style: true}), do: true
  def path_style?(%__MODULE__{provider: "r2"}), do: true
  def path_style?(%__MODULE__{}), do: false

  @doc "Returns the configured default max file size in bytes."
  @spec max_file_size_bytes(t()) :: pos_integer()
  def max_file_size_bytes(%__MODULE__{max_file_size_mb: mb}), do: mb * 1_000_000

  @doc """
  Builds keyword overrides for `ExAws.request/2` without mutating global
  `Application` environment.

  Returns `{:ok, overrides}` or `{:error, reason}` when required cloud settings
  (bucket, endpoint/host, or credentials) are missing.
  """
  @spec ex_aws_overrides(t()) :: {:ok, keyword()} | {:error, atom()}
  def ex_aws_overrides(%__MODULE__{} = config) do
    with :ok <- validate_bucket(config),
         {:ok, endpoint} <- resolve_endpoint(config),
         :ok <- validate_credentials(config) do
      region = resolve_region(config)

      overrides =
        [
          http_client: ExAws.Request.Req,
          json_codec: Jason,
          access_key_id: config.access_key_id,
          secret_access_key: config.secret_access_key,
          region: region,
          scheme: endpoint.scheme,
          host: endpoint.host
        ]
        |> maybe_put(:port, endpoint.port)
        |> maybe_put(:security_token, config.security_token)

      {:ok, overrides}
    end
  end

  @doc """
  Builds an `ExAws.Config` map for S3-compatible presigning without mutating
  global `Application` environment.
  """
  @spec ex_aws_config(t()) :: {:ok, map()} | {:error, atom()}
  def ex_aws_config(%__MODULE__{} = config) do
    with {:ok, overrides} <- ex_aws_overrides(config) do
      {:ok, ExAws.Config.new(:s3, overrides)}
    end
  end

  defp resolve_provider(env) do
    setting = Settings.Catalog.fetch!("storage:provider")

    if Keyword.get(env, :use_memory_backend, false) and Settings.origin(setting) == :default do
      "memory"
    else
      Settings.value(setting)
    end
  end

  defp default_local_root do
    Path.join([to_string(:code.priv_dir(:goodbase)), "uploads"])
  end

  defp validate_bucket(%__MODULE__{bucket: bucket}) when is_binary(bucket) and bucket != "",
    do: :ok

  defp validate_bucket(_config), do: {:error, :missing_bucket}

  defp validate_credentials(%__MODULE__{access_key_id: ak, secret_access_key: sk})
       when is_binary(ak) and ak != "" and is_binary(sk) and sk != "",
       do: :ok

  defp validate_credentials(_config), do: {:error, :missing_credentials}

  defp resolve_region(%__MODULE__{provider: "s3", region: region})
       when region in [nil, "", "auto"],
       do: "us-east-1"

  defp resolve_region(%__MODULE__{region: region}) when is_binary(region) and region != "",
    do: region

  defp resolve_region(%__MODULE__{provider: "s3"}), do: "us-east-1"
  defp resolve_region(_config), do: "auto"

  defp resolve_endpoint(%__MODULE__{endpoint: endpoint})
       when is_binary(endpoint) and endpoint != "" do
    parse_endpoint(endpoint)
  end

  defp resolve_endpoint(%__MODULE__{provider: "r2", r2_account_id: account_id})
       when is_binary(account_id) and account_id != "" do
    {:ok, %{scheme: "https://", host: "#{account_id}.r2.cloudflarestorage.com", port: nil}}
  end

  defp resolve_endpoint(%__MODULE__{provider: "r2"}), do: {:error, :missing_endpoint}

  defp resolve_endpoint(%__MODULE__{provider: "tigris"}) do
    {:ok, %{scheme: "https://", host: "t3.storage.dev", port: nil}}
  end

  defp resolve_endpoint(%__MODULE__{provider: "s3"} = config) do
    region = resolve_region(config)
    {:ok, %{scheme: "https://", host: "s3.#{region}.amazonaws.com", port: nil}}
  end

  defp resolve_endpoint(%__MODULE__{provider: "custom"}), do: {:error, :missing_endpoint}
  defp resolve_endpoint(_config), do: {:error, :unsupported_provider}

  defp parse_endpoint(raw) do
    normalized =
      if String.contains?(raw, "://"), do: String.trim(raw), else: "https://" <> String.trim(raw)

    case URI.parse(normalized) do
      %URI{scheme: scheme, host: host, port: port}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        explicit_port =
          if default_port?(scheme, port), do: nil, else: port

        {:ok, %{scheme: "#{scheme}://", host: host, port: explicit_port}}

      _other ->
        {:error, :invalid_endpoint}
    end
  end

  defp default_port?("https", 443), do: true
  defp default_port?("http", 80), do: true
  defp default_port?(_scheme, nil), do: true
  defp default_port?(_scheme, _port), do: false

  defp maybe_put(list, _key, nil), do: list
  defp maybe_put(list, _key, ""), do: list
  defp maybe_put(list, key, value), do: Keyword.put(list, key, value)
end
