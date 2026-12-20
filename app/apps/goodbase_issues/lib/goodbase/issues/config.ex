defmodule GoodBase.Issues.Config do
  @moduledoc """
  Runtime settings for `GoodBase.Issues`.

  Local error storage (`:local_enabled`), browser error ingestion
  (`:browser_enabled`), cloud forwarding (`:cloud_enabled`), and local
  retention (`:retention_days`) resolve through `GoodBase.Settings`
  (`GoodBase.Issues.SettingsSource`), so superadmins can override them live at
  `/admin/settings` unless locked by `ISSUES_*` environment variables.

  Local error storage is independent of GoodIssues Cloud forwarding
  (`:cloud_enabled` plus `:api_url`, `:api_key` and `:project_id`). An
  installation without cloud credentials still stores and displays errors
  locally under `/admin/errors`.
  """

  alias GoodBase.Settings
  alias GoodBase.Settings.Catalog

  @default_retention_days 30
  @default_local_capacity 128
  @default_cloud_max_in_flight 10
  @default_write_timeout_ms 2_000

  @type cloud_config :: %{
          api_url: String.t(),
          api_key: String.t(),
          project_id: String.t(),
          client: CanOpener.Client.t(),
          async: boolean(),
          max_in_flight: pos_integer()
        }

  @doc "Whether local error storage is enabled."
  @spec local_enabled?() :: boolean()
  def local_enabled? do
    setting("issues:local_enabled", fn ->
      Application.get_env(:goodbase_issues, :local_enabled, true) == true
    end)
  end

  @doc "Whether browser error ingestion is enabled."
  @spec browser_enabled?() :: boolean()
  def browser_enabled? do
    setting("issues:browser_enabled", fn ->
      Application.get_env(:goodbase_issues, :browser_enabled, true) == true
    end)
  end

  @doc "Whether GoodIssues Cloud forwarding is enabled."
  @spec cloud_enabled?() :: boolean()
  def cloud_enabled? do
    setting("issues:cloud_enabled", fn ->
      Application.get_env(:goodbase_issues, :cloud_enabled, true) == true
    end)
  end

  @doc "Whether GoodIssues Cloud forwarding is enabled and fully configured."
  @spec cloud_configured?() :: boolean()
  def cloud_configured?, do: match?({:ok, _config}, cloud_config())

  @doc """
  Returns `{:ok, cloud_config}` when cloud forwarding is enabled and all
  required credentials (`:api_url`, `:api_key`, `:project_id`) are present,
  otherwise `:disabled`.
  """
  @spec cloud_config() :: {:ok, cloud_config()} | :disabled
  def cloud_config do
    enabled? = cloud_enabled?()
    api_url = present_string(Application.get_env(:goodbase_issues, :api_url))
    api_key = present_string(Application.get_env(:goodbase_issues, :api_key))
    project_id = present_string(Application.get_env(:goodbase_issues, :project_id))

    if enabled? and api_url != nil and api_key != nil and project_id != nil do
      req_options = Application.get_env(:goodbase_issues, :req_options, [])

      client =
        GoodissuesEx.client(
          base_url: api_url,
          api_key: api_key,
          req_options: Keyword.merge([retry: false], req_options)
        )

      {:ok,
       %{
         api_url: api_url,
         api_key: api_key,
         project_id: project_id,
         client: client,
         async: Application.get_env(:goodbase_issues, :async, true) != false,
         max_in_flight: cloud_max_in_flight()
       }}
    else
      :disabled
    end
  end

  @doc "Days to keep local error occurrences before pruning."
  @spec retention_days() :: pos_integer()
  def retention_days do
    setting("issues:retention_days", fn ->
      positive_int(:retention_days, @default_retention_days)
    end)
  end

  @doc "Maximum queued local error writes before dropping excess events."
  @spec local_capacity() :: pos_integer()
  def local_capacity do
    positive_int(:local_capacity, @default_local_capacity)
  end

  @doc "Maximum concurrent GoodIssues Cloud HTTP tasks."
  @spec cloud_max_in_flight() :: pos_integer()
  def cloud_max_in_flight do
    positive_int(:cloud_max_in_flight, @default_cloud_max_in_flight)
  end

  @doc "Optional release identifier (e.g. git SHA or app version) attached to browser error beacons."
  @spec release() :: String.t() | nil
  def release do
    present_string(Application.get_env(:goodbase_issues, :release))
  end

  @doc "Database write timeout for local error persistence, in milliseconds."
  @spec write_timeout_ms() :: pos_integer()
  def write_timeout_ms do
    positive_int(:write_timeout_ms, @default_write_timeout_ms)
  end

  @doc "Extra parameter keys to redact in addition to built-in sensitive keys."
  @spec filter_parameters() :: [String.t()]
  def filter_parameters do
    phoenix_keys =
      case Application.get_env(:phoenix, :filter_parameters, []) do
        list when is_list(list) -> list
        _compiled_or_other -> []
      end

    issues_keys =
      case Application.get_env(:goodbase_issues, :filter_parameters, []) do
        list when is_list(list) -> list
        _other -> []
      end

    for key <- phoenix_keys ++ issues_keys,
        is_binary(key) or is_atom(key),
        do: key |> to_string() |> String.downcase()
  end

  defp setting(key, fallback) do
    case Catalog.fetch(key) do
      {:ok, setting} -> Settings.value(setting)
      :error -> fallback.()
    end
  end

  defp positive_int(key, default) do
    case Application.get_env(:goodbase_issues, key, default) do
      value when is_integer(value) and value > 0 -> value
      _other -> default
    end
  end

  defp present_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp present_string(_other), do: nil
end
