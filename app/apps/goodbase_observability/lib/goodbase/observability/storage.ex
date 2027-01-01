defmodule GoodBase.Observability.Storage do
  @moduledoc "Resolves a single installation target and checks its identity before collection."
  use GenServer
  require Logger

  alias GoodBase.Observability
  alias GoodBase.Observability.{Collector, Repo, Retention, Schema, Writer}

  @interval 30_000
  @modes %{"shared" => :shared, "pool" => :pool, "database" => :database}
  @settings "config :goodbase_observability, GoodBase.Observability"
  @repo_settings "config :goodbase_observability, GoodBase.Observability.Repo"
  @repo_keys %{
    shared: [],
    pool: [:pool_size],
    database: [:url, :pool_size, :ssl, :socket_options]
  }

  @typedoc "A storage target that passed validation. `connection` holds credentials: never log it."
  @type config :: %{
          mode: :shared | :pool | :database,
          repo: module(),
          pool_size: pos_integer() | nil,
          connection: keyword() | nil
        }

  @typedoc "The setting to fix, the mode it was checked for and a message naming it."
  @type config_error :: %{
          setting: atom(),
          mode: :shared | :pool | :database | nil,
          message: String.t()
        }

  @doc """
  The single parser of the storage setting and its connection settings.

  `:storage` in #{@settings} wins over `OBSERVABILITY_STORAGE`, and either is
  `:shared`, `:pool`, `:database` or the same name as a string. Unset or nil
  means shared. Any other value is an error naming `:storage`, checked before
  the URL or pool size.
  """
  @spec config() :: {:ok, config()} | {:error, config_error()}
  def config do
    opts = Application.get_env(:goodbase_observability, Observability, [])
    repo_opts = Application.get_env(:goodbase_observability, Repo, [])
    url = repo_opts[:url] || System.get_env("OBSERVABILITY_DATABASE_URL")

    with {:ok, mode} <- mode(opts[:storage]),
         :ok <- separate_url(mode, url),
         :ok <- repo_keys(mode, Keyword.keys(repo_opts) -- @repo_keys[mode]),
         {:ok, size} <- pool_size(mode, repo_opts),
         {:ok, connection} <- connection(mode, url, repo_opts) do
      repo = if mode == :shared, do: GoodBase.Repo, else: Repo
      {:ok, %{mode: mode, repo: repo, pool_size: size, connection: connection}}
    end
  end

  defp mode(nil), do: mode(System.get_env("OBSERVABILITY_STORAGE", "shared"))
  defp mode(mode) when mode in [:shared, :pool, :database], do: {:ok, mode}
  defp mode(name) when is_map_key(@modes, name), do: {:ok, @modes[name]}

  defp mode(other) do
    error(
      :storage,
      nil,
      ":storage in #{@settings} (or OBSERVABILITY_STORAGE) must be shared, pool or " <>
        "database, not #{inspect(other)}."
    )
  end

  defp separate_url(mode, url) when mode != :database and url != nil do
    error(
      :url,
      mode,
      "OBSERVABILITY_DATABASE_URL (or :url in #{@repo_settings}) names a separate database, " <>
        "but storage is #{mode}. Unset it, or set OBSERVABILITY_STORAGE=database."
    )
  end

  defp separate_url(:database, nil),
    do:
      error(
        :url,
        :database,
        "OBSERVABILITY_STORAGE=database requires OBSERVABILITY_DATABASE_URL."
      )

  defp separate_url(_, _), do: :ok

  defp repo_keys(_, []), do: :ok

  defp repo_keys(mode, [key | _] = extra) do
    error(
      key,
      mode,
      "#{@repo_settings} sets #{Enum.map_join(extra, ", ", &inspect/1)}, which #{mode} " <>
        "storage cannot use. Remove them" <>
        if(mode == :database, do: ".", else: ", or set OBSERVABILITY_STORAGE=database.")
    )
  end

  defp pool_size(:shared, _), do: {:ok, nil}

  defp pool_size(mode, opts) do
    case Keyword.get(opts, :pool_size, if(mode == :pool, do: 2, else: 5)) do
      size when is_integer(size) and size > 0 ->
        {:ok, size}

      size ->
        error(
          :pool_size,
          mode,
          ":pool_size in #{@repo_settings} must be a positive integer, not #{inspect(size)}."
        )
    end
  end

  defp connection(:database, url, opts) do
    case database_url(url, opts[:ssl]) do
      nil ->
        error(
          :url,
          :database,
          "OBSERVABILITY_DATABASE_URL (or :url in #{@repo_settings}) must be a postgres:// " <>
            "URL naming one database, with ?ssl= only if it matches :ssl."
        )

      target ->
        {:ok, opts |> Keyword.take([:ssl, :socket_options]) |> Keyword.put(:url, target)}
    end
  end

  defp connection(_, _, _), do: {:ok, nil}

  defp database_url(url, ssl) when is_binary(url) do
    uri = URI.new!(url)

    if uri.scheme in ~w(postgres postgresql ecto) and uri.host not in [nil, ""] and
         is_nil(uri.fragment) and is_binary(uri.path) and Regex.match?(~r/\A\/[^\/]+\z/, uri.path) do
      normalize_tls(url, uri.query, ssl)
    end
  rescue
    ArgumentError -> nil
    URI.Error -> nil
  end

  defp database_url(_, _), do: nil

  # Ecto logs the full SSL options when the URL also enables TLS.
  defp normalize_tls(url, nil, _), do: url
  defp normalize_tls(url, query, nil) when query in ["ssl=true", "ssl=false"], do: url

  defp normalize_tls(url, "ssl=true", value) when value == true or is_list(value),
    do: String.replace_suffix(url, "?ssl=true", "")

  defp normalize_tls(url, "ssl=false", false), do: String.replace_suffix(url, "?ssl=false", "")
  defp normalize_tls(_, _, _), do: nil

  defp error(setting, mode, message),
    do: {:error, %{setting: setting, mode: mode, message: message}}

  @doc "Resolves local configuration without connecting or exposing credentials."
  @spec resolve() :: {:ok, map()} | {:error, atom()}
  def resolve do
    opts = Application.get_env(:goodbase_observability, Observability, [])
    id = opts[:target_id] || System.get_env("OBSERVABILITY_TARGET_ID")
    epoch = opts[:epoch] || System.get_env("OBSERVABILITY_EPOCH")

    with {:ok, %{mode: mode, repo: repo}} <- config(),
         {:ok, target_id} <- uuid(id),
         {:ok, epoch} <- uuid(epoch) do
      {:ok, %{mode: mode, repo: repo, target_id: target_id, epoch: epoch}}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp uuid(id) when is_binary(id) and byte_size(id) == 36, do: Ecto.UUID.cast(id)
  defp uuid(_), do: :error

  @doc "Returns the runtime's pinned Repo, or nil if storage is unavailable."
  @spec repo() :: module() | nil
  def repo do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, :repo)
  end

  @doc "Last preflight result and last successful verification time, without connection details."
  @spec health() :: map()
  def health do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, :health),
      else: %{status: :disabled, last_verified_at: nil, retrying: false}
  end

  @doc "Runs a metrics transaction only while the pinned identity and epoch remain unfenced."
  @spec write_transaction((module() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def write_transaction(fun) do
    case ready_target() do
      nil ->
        {:error, :unavailable}

      target ->
        target.repo.transact(
          fn -> with_epoch(target, fun) end,
          queue: false,
          timeout: 1_000,
          log: false,
          telemetry_event: nil
        )
    end
  end

  @doc "Serializes maintenance and flushes without queuing behind another node."
  @spec try_lock(module()) :: :ok | {:error, :busy}
  def try_lock(repo) do
    true = repo.in_transaction?()

    sql =
      "SELECT pg_try_advisory_xact_lock(hashtextextended('goodbase_observability', 0)), set_config('statement_timeout', '1000', true)"

    case repo.query!(sql, [], log: false, telemetry_event: nil, timeout: 1_000).rows do
      [[true, _]] -> :ok
      [[false, _]] -> {:error, :busy}
    end
  end

  defp with_epoch(target, fun) do
    case Schema.lock(target) do
      :ready -> fun.(target.repo)
      reason -> {:error, reason}
    end
  end

  defp ready_target do
    # A terminating writer cannot call back into the process stopping it.
    :ets.lookup_element(__MODULE__, :target, 2, nil)
  rescue
    ArgumentError -> nil
  end

  @doc "Starts verification asynchronously. No serving node runs DDL."
  @spec start_link({map(), boolean()}) :: GenServer.on_start()
  def start_link(args), do: GenServer.start_link(__MODULE__, args, name: __MODULE__)

  @impl true
  def init({target, enabled}) do
    :ets.new(__MODULE__, [:named_table, :protected])
    send(self(), :verify)

    {:ok,
     %{
       target: target,
       enabled: enabled,
       status: :starting,
       last_verified_at: nil,
       timer: nil,
       retention: nil
     }}
  end

  @impl true
  def handle_call(:repo, _, state),
    do: {:reply, if(state.status == :ready, do: state.target.repo), state}

  def handle_call(:health, _, state) do
    {:reply,
     %{
       status: state.status,
       retention: state.retention,
       last_verified_at: state.last_verified_at,
       retrying: state.status != :ready
     }, state}
  end

  @impl true
  def handle_info(:verify, state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    preflight = status(state.target)

    if preflight == :ready,
      do: :ets.insert(__MODULE__, {:target, state.target}),
      else: :ets.delete(__MODULE__, :target)

    result = reconcile(preflight, state.enabled)
    retention = monitor_retention(result, state)
    report_change(state.status, result)
    verified = if result == :ready, do: DateTime.utc_now(), else: state.last_verified_at
    timer = Process.send_after(self(), :verify, @interval)

    {:noreply,
     %{state | status: result, last_verified_at: verified, timer: timer, retention: retention}}
  end

  defp monitor_retention(:ready, state) do
    health = Retention.health()
    previous = state.retention && state.retention.status

    if health.status != previous and health.status != :ok do
      Logger.warning(
        "Observability retention: #{health.status}; check goodbase_observability:retention and storage limits"
      )
    end

    health
  end

  defp monitor_retention(_, _) do
    :ets.delete(__MODULE__, :target)
    nil
  end

  defp report_change(same, same), do: :ok
  defp report_change(:starting, :ready), do: :ok
  defp report_change(_, :ready), do: Logger.info("Observability storage: recovered")

  defp report_change(_, reason),
    do: Logger.warning("Observability storage: #{reason}; retrying in 30s")

  defp reconcile(:ready, enabled) do
    collection = if enabled, do: [Collector, Writer], else: []

    maintenance =
      if Application.get_env(:goodbase, :selected_workloads) &&
           GoodBase.Workloads.enabled?(:goodbase_observability, :retention),
         do: [Retention],
         else: []

    Enum.reduce_while(collection ++ maintenance, :ready, fn child, _ ->
      case ensure_child(child) do
        {:ok, _} -> {:cont, :ready}
        {:error, {:already_started, _}} -> {:cont, :ready}
        {:error, :running} -> {:cont, :ready}
        {:error, _} -> {:halt, :collector_unavailable}
      end
    end)
  end

  defp reconcile(:unavailable, _), do: :unavailable

  defp reconcile(reason, _) do
    for child <- [Retention, Writer, Collector],
        Supervisor.terminate_child(Observability, child) == :ok do
      Supervisor.delete_child(Observability, child)
    end

    reason
  end

  defp ensure_child(child) do
    case Supervisor.start_child(Observability, child) do
      {:error, :already_present} -> Supervisor.restart_child(Observability, child)
      result -> result
    end
  end

  @doc "Read-only deployment preflight."
  @spec status(map()) :: atom()
  defdelegate status(target), to: Schema
end
