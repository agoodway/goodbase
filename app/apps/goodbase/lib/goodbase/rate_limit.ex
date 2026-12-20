defmodule GoodBase.RateLimit do
  @moduledoc """
  Rate limiting backed by Hammer.

  Uses an ETS fixed-window store (`GoodBase.RateLimit.Store`) synchronized
  across clustered nodes over `GoodBase.PubSub` (`GoodBase.RateLimit.Listener`).
  When a hit is allowed locally, the increment is broadcast to sibling nodes;
  denied hits are not broadcast so floods do not amplify cluster traffic.

  Upstream limits use named buckets (`check/3`) managed through
  `GoodBase.Settings` (`GoodBase.Settings.Sources.RateLimit`), so superadmins
  can change limits and window lengths live at `/admin/settings` without a
  deploy. Defaults can also be set in config (and `RATE_LIMIT_ENABLED` locks
  the master toggle):

      config :goodbase, GoodBase.RateLimit,
        enabled: true,
        buckets: [
          api: [window_seconds: 60, limit: 300],
          login_email: false
        ]

  A user app can call `check/3` or `hit/4` directly for product limits, add its
  own named buckets under `:buckets`, or swap `:backend` to a custom Hammer
  module (such as one backed by `Hammer.Redis`). When a custom `:backend` is
  configured, `children/0` returns `[]` so the user app supervises it itself.

  OAuth Dynamic Client Registration keeps its Postgres-backed limiter in
  `GoodBase.Oauth.RateLimit` so client-creation counters survive restarts and
  stay strict across nodes.
  """
  use Supervisor

  alias GoodBase.Hooks
  alias GoodBase.Hooks.{Context, Definition, Dispatcher, Runtime}
  alias GoodBase.RateLimit.{Listener, Store}
  alias GoodBase.Settings
  alias GoodBase.Settings.Catalog
  alias GoodBase.Settings.Sources.RateLimit, as: RateLimitSource

  @behaviour Hooks.Source
  @key "rate_limit.bucket"
  @topic "goodbase:rate_limit"

  @type result :: {:allow, non_neg_integer()} | {:deny, pos_integer()}

  @doc """
  Supervision children for `GoodBase.Application`: this supervisor when using
  the built-in ETS store, or `[]` when a custom backend module is configured.
  """
  @spec children() :: [Supervisor.child_spec() | module()]
  def children do
    if backend() == Store, do: [__MODULE__], else: []
  end

  @doc "Starts the ETS store and PubSub sync listener."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl Supervisor
  def init(opts) do
    store_opts =
      Keyword.merge(
        [
          clean_period: config(:clean_period, :timer.minutes(1)),
          key_older_than: config(:key_older_than, :timer.hours(24))
        ],
        Keyword.get(opts, :store_opts, [])
      )

    children =
      [{Store, store_opts}] ++ listener_children(Keyword.get(opts, :pubsub, pubsub()))

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc "The PubSub topic used to synchronize increments across nodes."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc """
  Whether rate limiting is active. Reads `"rate_limit:enabled"` from
  `GoodBase.Settings` (env lock `RATE_LIMIT_ENABLED`, override, config, or
  default `true`).
  """
  @spec enabled?() :: boolean()
  def enabled?, do: Settings.get("rate_limit:enabled")

  @doc "Hammer backend configured under `:backend`, defaulting to `GoodBase.RateLimit.Store`."
  @spec backend() :: module()
  def backend, do: config(:backend, Store)

  @doc """
  Effective `[scale: ms, limit: n]` settings for a named bucket, `false` when
  disabled, or `nil` when unknown.

  Upstream buckets resolve through `GoodBase.Settings` (so overrides saved at
  `/admin/settings` apply immediately, and a limit of `0` disables the bucket).
  Custom buckets resolve from `config :goodbase, GoodBase.RateLimit, buckets: [...]`.
  """
  @spec bucket_config(atom()) :: keyword() | false | nil
  def bucket_config(bucket) when is_atom(bucket) do
    if bucket in RateLimitSource.bucket_names() do
      upstream_bucket_config(bucket)
    else
      custom_bucket_config(bucket)
    end
  end

  @doc """
  Records `increment` against `key` in a `scale`-millisecond window with
  maximum `limit`. Returns `{:allow, count}` or `{:deny, retry_after_ms}`.

  Keys must be binaries so switching to string-keyed backends (like Redis)
  works without changing callers.
  """
  @spec hit(String.t(), pos_integer(), pos_integer(), pos_integer()) :: result()
  def hit(key, scale, limit, increment \\ 1)
      when is_binary(key) and is_integer(scale) and scale > 0 and is_integer(limit) and
             limit > 0 and is_integer(increment) and increment > 0 do
    if enabled?() do
      do_hit(backend(), key, scale, limit, increment)
    else
      {:allow, increment}
    end
  end

  @doc """
  Checks a named bucket for `identifier`, composing the key as
  `"\#{bucket}:\#{identifier}"` and emitting `[:goodbase, :rate_limit, :denied]`
  telemetry when denied.

  Pass `:scale` and `:limit` in `opts` for ad-hoc buckets not listed in config,
  `:increment` for weighted costs, and `:account_id` to tag denial telemetry.
  """
  @spec check(atom(), String.t(), keyword()) :: result()
  def check(bucket, identifier, opts \\ []) when is_atom(bucket) and is_binary(identifier) do
    case resolve_bucket(bucket, identifier, opts) do
      false ->
        {:allow, 0}

      {scale, limit} ->
        increment = Keyword.get(opts, :increment, 1)
        result = hit("#{bucket}:#{identifier}", scale, limit, increment)
        maybe_emit_denied(result, bucket, opts)
        result
    end
  end

  @doc """
  Checks a list of `{bucket, identifier}` pairs in order, skipping any entry
  whose identifier is `nil` or blank. Stops at the first denial.
  """
  @spec check_all([{atom(), String.t() | nil}], keyword()) :: :ok | {:deny, pos_integer()}
  def check_all(checks, opts \\ []) when is_list(checks) do
    Enum.reduce_while(checks, :ok, fn {bucket, identifier}, :ok ->
      case check_entry(bucket, identifier, opts) do
        :ok -> {:cont, :ok}
        {:deny, _retry_after_ms} = denied -> {:halt, denied}
      end
    end)
  end

  @doc """
  Converts Hammer's millisecond `retry_after` wait time into whole seconds for
  HTTP `Retry-After` headers, rounding up and flooring at 1 second.
  """
  @spec retry_after_seconds(non_neg_integer()) :: pos_integer()
  def retry_after_seconds(retry_after_ms) when is_integer(retry_after_ms) do
    max(ceil(retry_after_ms / 1_000), 1)
  end

  @doc "Clears all counters in the local ETS store. Intended for tests."
  @spec reset() :: :ok
  def reset do
    case :ets.whereis(Store) do
      :undefined -> :ok
      _tid -> true = :ets.delete_all_objects(Store)
    end

    :ok
  end

  defp check_entry(_bucket, nil, _opts), do: :ok
  defp check_entry(_bucket, "", _opts), do: :ok

  defp check_entry(bucket, identifier, opts) when is_binary(identifier) do
    case check(bucket, identifier, opts) do
      {:allow, _count} -> :ok
      {:deny, retry_after_ms} -> {:deny, retry_after_ms}
    end
  end

  defp do_hit(Store, key, scale, limit, increment) do
    case Store.hit(key, scale, limit, increment) do
      {:allow, _count} = allowed ->
        broadcast_inc(key, scale, increment)
        allowed

      {:deny, _retry_after} = denied ->
        denied
    end
  end

  defp do_hit(custom_backend, key, scale, limit, 1) do
    custom_backend.hit(key, scale, limit)
  end

  defp do_hit(custom_backend, key, scale, limit, increment) do
    custom_backend.hit(key, scale, limit, increment)
  end

  defp broadcast_inc(key, scale, increment) do
    with server when is_atom(server) and not is_nil(server) <- pubsub(),
         listener_pid when is_pid(listener_pid) <- Process.whereis(Listener) do
      Phoenix.PubSub.broadcast_from(
        server,
        listener_pid,
        @topic,
        {:inc, node(), key, scale, increment}
      )
    else
      _ -> :ok
    end
  end

  defp upstream_bucket_config(bucket) do
    configured = configured_bucket(bucket)
    limit_setting = Catalog.fetch!("rate_limit:#{bucket}_limit")
    window_setting = Catalog.fetch!("rate_limit:#{bucket}_window_seconds")
    limit = Settings.value(limit_setting)

    cond do
      configured == false and Settings.origin(limit_setting) != :override ->
        false

      limit == 0 ->
        false

      true ->
        [scale: resolve_upstream_scale(window_setting, configured), limit: limit]
    end
  end

  defp resolve_upstream_scale(window_setting, configured) do
    case {Settings.origin(window_setting), configured} do
      {:default, opts} when is_list(opts) ->
        configured_scale(opts) || Settings.value(window_setting) * 1_000

      _ ->
        Settings.value(window_setting) * 1_000
    end
  end

  defp custom_bucket_config(bucket) do
    case configured_bucket(bucket) do
      false -> false
      nil -> nil
      opts when is_list(opts) -> normalize_custom_bucket(opts)
    end
  end

  defp normalize_custom_bucket(opts) do
    limit = Keyword.fetch!(opts, :limit)

    if limit == 0 do
      false
    else
      scale =
        configured_scale(opts) ||
          Keyword.fetch!(opts, :window_seconds) * 1_000

      [scale: scale, limit: limit]
    end
  end

  defp configured_scale(opts) do
    case Keyword.fetch(opts, :scale) do
      {:ok, ms} when is_integer(ms) and ms > 0 -> ms
      _ -> nil
    end
  end

  defp configured_bucket(bucket) do
    config(:buckets, []) |> Keyword.get(bucket)
  end

  @impl Hooks.Source
  def hooks do
    [
      %Definition{
        key: @key,
        version: 1,
        scope: :installation,
        kind: :resolve,
        input: %{"bucket" => :string, "window_ms" => :integer, "limit" => :integer},
        output: %{"limit" => :integer, "window_ms" => :integer}
      }
    ]
  end

  @doc "Reserves the installation override for the configured resolver before publication."
  @spec validate_overlap!(Runtime.t()) :: :ok
  def validate_overlap!(rt), do: validate_overlap!(rt, config(:limit_resolver, nil))

  defp validate_overlap!(rt, {mod, fun}) do
    if h = List.first(Map.get(rt.catalog.handlers, @key, [])) do
      raise ArgumentError,
            "#{@key} #{inspect(h.provider)} #{h.id} conflicts with limit_resolver #{inspect(mod)}.#{fun}/3"
    end

    :ok
  end

  defp validate_overlap!(_, _), do: :ok

  defp resolve_bucket(bucket, identifier, opts) do
    with {_, _} = default <- default_bucket(bucket, opts) do
      rt = Hooks.runtime()
      resolver = config(:limit_resolver, nil)
      :ok = validate_overlap!(rt, resolver)

      host = fn -> host_bucket(resolver, bucket, identifier, opts, default) end

      resolve_host(rt, bucket, default, host)
    end
  end

  defp resolve_host(rt, bucket, {scale, count}, host) do
    if Map.has_key?(rt.catalog.sources, __MODULE__) do
      data = %{"bucket" => Atom.to_string(bucket), "window_ms" => scale, "limit" => count}

      default = fn ->
        {window, limit} = host.()
        {:ok, %{"window_ms" => window, "limit" => limit}}
      end

      case Dispatcher.resolve(rt, Context.installation!(nil), @key, data, default) do
        {:ok, %{"window_ms" => window, "limit" => limit}} when window > 0 and limit > 0 ->
          {window, limit}

        _ ->
          raise ArgumentError, "invalid rate limit resolution for #{inspect(bucket)}"
      end
    else
      host.()
    end
  end

  defp host_bucket({mod, fun}, bucket, identifier, opts, default) do
    context = Keyword.get(opts, :context, Map.new(opts))

    case apply(mod, fun, [bucket, identifier, context]) do
      {:ok, {limit, window}}
      when is_integer(limit) and limit > 0 and is_integer(window) and window > 0 ->
        {window, limit}

      _ ->
        default
    end
  end

  defp host_bucket(_, _, _, _, default), do: default

  defp default_bucket(bucket, opts) do
    case bucket_config(bucket) do
      false ->
        false

      cfg when is_list(cfg) ->
        {Keyword.fetch!(cfg, :scale), Keyword.fetch!(cfg, :limit)}

      nil ->
        resolve_inline_bucket(bucket, opts)
    end
  end

  defp resolve_inline_bucket(bucket, opts) do
    case {Keyword.get(opts, :scale), Keyword.get(opts, :limit)} do
      {scale, limit} when is_integer(scale) and is_integer(limit) ->
        {scale, limit}

      _ ->
        raise ArgumentError, "unknown rate limit bucket: #{inspect(bucket)}"
    end
  end

  defp maybe_emit_denied({:deny, retry_after_ms}, bucket, opts) do
    metadata =
      case Keyword.get(opts, :account_id) do
        nil -> %{bucket: bucket}
        account_id -> %{bucket: bucket, account_id: account_id}
      end

    :telemetry.execute(
      [:goodbase, :rate_limit, :denied],
      %{count: 1, retry_after_ms: retry_after_ms},
      metadata
    )
  end

  defp maybe_emit_denied({:allow, _count}, _bucket, _opts), do: :ok

  defp listener_children(server) when is_atom(server) and not is_nil(server) do
    [{Listener, pubsub: server, topic: @topic, store: Store}]
  end

  defp listener_children(_), do: []

  defp pubsub do
    case config(:pubsub, GoodBase.PubSub) do
      false -> nil
      server -> server
    end
  end

  defp config(key, default) do
    :goodbase |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
  end
end
