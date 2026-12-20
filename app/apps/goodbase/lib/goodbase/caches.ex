defmodule GoodBase.Caches do
  @moduledoc """
  Inspects and clears the application's registered caches (`GoodBase.Caches.Catalog`)
  for superadmins.

  Reads inspect the current BEAM node (`node()`) with Nebulex telemetry disabled
  so browsing `/admin/caches` does not distort live hit/miss counters. Clears
  and flushes on distributed caches (`Nebulex.Adapters.Coherent` and
  `Nebulex.Adapters.Replicated`) fan out across every connected node via `:erpc`,
  single-key evictions propagate through each cache's adapter, and settings
  reloads broadcast over `GoodBase.PubSub`.

  Every read and mutation requires a superadmin `GoodBase.Accounts.Scope`, and
  every mutation records an entry in `GoodBase.Audit`.
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Audit
  alias GoodBase.Caches.{Catalog, Namespace, Spec}
  alias GoodBase.DebugLog.Registry, as: DebugLogRegistry
  alias GoodBase.DebugLog.Sanitizer
  alias GoodBase.Repo
  alias GoodBase.Settings.Catalog, as: SettingsCatalog
  alias GoodBase.Settings.Setting

  require Logger

  @max_scan_entries 5_000
  @stream_page_size 500
  @delete_chunk_size 500
  @default_limit 50
  @max_limit 500
  @max_key_display 240
  @max_value_bytes 32_768
  @cluster_rpc_timeout_ms 10_000
  @other_namespace_id "other"
  @other_namespace_label "Other"

  @type stats :: %{
          hits: non_neg_integer(),
          misses: non_neg_integer(),
          hit_rate: float() | nil,
          writes: non_neg_integer(),
          updates: non_neg_integer(),
          deletions: non_neg_integer(),
          evictions: non_neg_integer(),
          expirations: non_neg_integer()
        }

  @type namespace_summary :: %{
          id: String.t(),
          label: String.t(),
          description: String.t() | nil,
          count: non_neg_integer(),
          clearable?: boolean()
        }

  @type cache_summary :: %{
          id: String.t(),
          name: String.t(),
          running?: boolean(),
          enabled?: boolean(),
          bypass?: boolean(),
          entry_count: non_neg_integer() | nil,
          memory_used: non_neg_integer() | nil,
          memory_total: non_neg_integer() | nil,
          inspectable?: boolean(),
          clearable?: boolean(),
          reloadable?: boolean()
        }

  @type cache_snapshot :: %{
          spec: Spec.t(),
          node: node(),
          cluster_size: pos_integer(),
          cluster_wide?: boolean(),
          running?: boolean(),
          enabled?: boolean(),
          bypass?: boolean(),
          adapter: module() | nil,
          topology: String.t(),
          entry_count: non_neg_integer() | nil,
          memory_used: non_neg_integer() | nil,
          memory_total: non_neg_integer() | nil,
          stats: stats() | nil,
          reload_ms: pos_integer() | nil,
          namespaces: [namespace_summary()],
          entries_supported?: boolean(),
          scan_truncated?: boolean()
        }

  @type entry :: %{
          id: String.t(),
          key: term(),
          key_display: String.t(),
          namespace_id: String.t(),
          namespace_label: String.t(),
          ttl_ms: non_neg_integer() | :infinity | nil,
          deletable?: boolean()
        }

  @type entry_detail :: %{
          id: String.t(),
          key_display: String.t(),
          namespace_id: String.t(),
          namespace_label: String.t(),
          ttl_ms: non_neg_integer() | :infinity | nil,
          size_bytes: non_neg_integer(),
          value_formatted: String.t(),
          redacted?: boolean(),
          deletable?: boolean()
        }

  @doc "Lightweight status summary for every registered cache on this node."
  @spec list_summaries(Scope.t()) :: {:ok, [cache_summary()]} | {:error, :unauthorized}
  def list_summaries(scope) do
    with :ok <- guard_superadmin(scope) do
      {:ok, Enum.map(Catalog.list(), &summary/1)}
    end
  end

  @doc "Detailed runtime snapshot for a registered cache on this node."
  @spec inspect_cache(Scope.t(), String.t() | Spec.t()) ::
          {:ok, cache_snapshot()} | {:error, :unauthorized | :not_found}
  def inspect_cache(scope, spec_or_id) do
    with :ok <- guard_superadmin(scope),
         {:ok, spec} <- resolve_spec(spec_or_id) do
      {:ok, build_snapshot(spec)}
    end
  end

  @doc """
  Lists entries in an inspectable cache on this node.

  ## Options

    * `:namespace` - filter to one namespace id (or `"other"`).
    * `:query` - case-insensitive substring match against the formatted key.
    * `:limit` - maximum number of entries to return (default `50`, max `500`).
  """
  @spec list_entries(Scope.t(), String.t() | Spec.t(), keyword()) ::
          {:ok,
           %{
             entries: [entry()],
             total_matched: non_neg_integer(),
             scan_truncated?: boolean()
           }}
          | {:error, :unauthorized | :not_found | :not_inspectable | :unavailable}
  def list_entries(scope, spec_or_id, opts \\ []) when is_list(opts) do
    with :ok <- guard_superadmin(scope),
         {:ok, spec} <- resolve_spec(spec_or_id),
         :ok <- ensure_inspectable(spec) do
      do_list_entries(spec, opts)
    end
  end

  @doc """
  Fetches a single entry's metadata and sanitized value preview from an
  inspectable cache on this node.
  """
  @spec inspect_entry(Scope.t(), String.t() | Spec.t(), term()) ::
          {:ok, entry_detail()}
          | {:error, :unauthorized | :not_found | :not_inspectable | :unavailable}
  def inspect_entry(scope, spec_or_id, key) do
    with :ok <- guard_superadmin(scope),
         {:ok, spec} <- resolve_spec(spec_or_id),
         :ok <- ensure_inspectable(spec) do
      do_inspect_entry(spec, key)
    end
  end

  @doc """
  Evicts a single key from a clearable, inspectable cache and propagates the
  invalidation across cluster nodes.
  """
  @spec delete_entry(Scope.t(), String.t() | Spec.t(), term()) ::
          :ok | {:error, :unauthorized | :not_found | :not_supported | :unavailable}
  def delete_entry(scope, spec_or_id, key) do
    with :ok <- guard_superadmin(scope),
         {:ok, spec} <- resolve_spec(spec_or_id),
         :ok <- ensure_clearable(spec),
         :ok <- ensure_inspectable_for_delete(spec),
         :ok <- do_delete_entry(spec, key) do
      {ns_id, _ns_label} = classify_key(spec, key)

      Audit.log(scope, "cache.entry_deleted", {"cache", spec.id},
        metadata: %{
          "cache" => spec.id,
          "namespace" => ns_id,
          "key" => format_key(key)
        }
      )

      :ok
    end
  end

  @doc """
  Clears every entry belonging to `namespace_id` (or `"other"`) from a clearable
  cache, coordinating across every connected node for clustered caches.
  """
  @spec clear_namespace(Scope.t(), String.t() | Spec.t(), String.t()) ::
          {:ok, non_neg_integer()}
          | {:error, :unauthorized | :not_found | :not_supported | :unavailable}
  def clear_namespace(scope, spec_or_id, namespace_id) when is_binary(namespace_id) do
    with :ok <- guard_superadmin(scope),
         {:ok, spec} <- resolve_spec(spec_or_id),
         :ok <- ensure_clearable(spec),
         :ok <- validate_namespace_id(spec, namespace_id),
         {:ok, count} <- do_clear_namespace(spec, namespace_id) do
      Audit.log(scope, "cache.namespace_cleared", {"cache", spec.id},
        metadata: %{
          "cache" => spec.id,
          "namespace" => namespace_id,
          "deleted_count" => count
        }
      )

      {:ok, count}
    end
  end

  @doc """
  Flushes all entries from a clearable cache, coordinating across every
  connected node for clustered caches.
  """
  @spec flush_cache(Scope.t(), String.t() | Spec.t()) ::
          {:ok, non_neg_integer()}
          | {:error, :unauthorized | :not_found | :not_supported | :unavailable}
  def flush_cache(scope, spec_or_id) do
    with :ok <- guard_superadmin(scope),
         {:ok, spec} <- resolve_spec(spec_or_id),
         :ok <- ensure_clearable(spec),
         {:ok, count} <- do_flush_cache(spec) do
      Audit.log(scope, "cache.flushed", {"cache", spec.id},
        metadata: %{
          "cache" => spec.id,
          "deleted_count" => count
        }
      )

      {:ok, count}
    end
  end

  @doc """
  Reloads a reloadable cache (such as `GoodBase.Settings.Cache`) from its system
  of record on this node and broadcasts the reload to peer nodes.
  """
  @spec reload_cache(Scope.t(), String.t() | Spec.t()) ::
          :ok | {:error, :unauthorized | :not_found | :not_supported | :unavailable}
  def reload_cache(scope, spec_or_id) do
    with :ok <- guard_superadmin(scope),
         {:ok, spec} <- resolve_spec(spec_or_id),
         :ok <- ensure_reloadable(spec),
         :ok <- do_reload_cache(spec) do
      Audit.log(scope, "cache.reloaded", {"cache", spec.id}, metadata: %{"cache" => spec.id})
      :ok
    end
  end

  @doc "Formats an arbitrary Elixir term key into a bounded single-line string."
  @spec format_key(term()) :: String.t()
  def format_key(key) when is_binary(key), do: truncate_string(key, @max_key_display)

  def format_key(key) do
    key
    |> inspect(limit: 20, printable_limit: @max_key_display)
    |> truncate_string(@max_key_display)
  end

  @doc "Maximum number of keys scanned per view request."
  @spec max_scan_entries() :: pos_integer()
  def max_scan_entries, do: @max_scan_entries

  @doc "Maximum number of entries returned by `list_entries/3`."
  @spec max_entries_limit() :: pos_integer()
  def max_entries_limit, do: @max_limit

  @doc """
  Clears all keys matching `namespace_id` on the local node for a cataloged Nebulex cache.

  Invoked across cluster nodes by `clear_namespace/3` via `:erpc.multicall/5`.
  """
  @spec clear_namespace_node(String.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :unavailable}
  def clear_namespace_node(spec_id, namespace_id, delete_opts) do
    with {:ok, %Spec{kind: :nebulex} = spec} <- Catalog.fetch(spec_id),
         true <- running?(spec) do
      with_cache(spec, fn -> clear_nebulex_namespace_local(spec, namespace_id, delete_opts) end)
    else
      _other -> {:error, :unavailable}
    end
  end

  @doc """
  Flushes all keys on the local node for a cataloged Nebulex cache.

  Invoked across cluster nodes by `flush_cache/2` via `:erpc.multicall/5`.
  """
  @spec flush_cache_node(String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :unavailable}
  def flush_cache_node(spec_id, delete_opts) do
    with {:ok, %Spec{kind: :nebulex} = spec} <- Catalog.fetch(spec_id),
         true <- running?(spec) do
      with_cache(spec, fn -> flush_nebulex_cache_local(spec.module, delete_opts) end)
    else
      _other -> {:error, :unavailable}
    end
  end

  defp summary(%Spec{kind: :nebulex} = spec) do
    if running?(spec) do
      info = nebulex_info(spec)
      bypass? = bypass_adapter?(info)
      count = if bypass?, do: 0, else: nebulex_count(spec)
      memory = info[:memory] || %{}

      %{
        id: spec.id,
        name: spec.name,
        running?: true,
        enabled?: cache_enabled?(spec),
        bypass?: bypass?,
        entry_count: count,
        memory_used: memory[:used],
        memory_total: memory[:total],
        inspectable?: spec.inspectable?,
        clearable?: spec.clearable?,
        reloadable?: spec.reloadable?
      }
    else
      unavailable_summary(spec)
    end
  end

  defp summary(%Spec{module: mod} = spec) do
    info = mod.info()

    %{
      id: spec.id,
      name: spec.name,
      running?: info.running?,
      enabled?: true,
      bypass?: false,
      entry_count: info.entry_count,
      memory_used: info.memory_bytes,
      memory_total: nil,
      inspectable?: spec.inspectable?,
      clearable?: spec.clearable?,
      reloadable?: spec.reloadable?
    }
  end

  defp unavailable_summary(%Spec{} = spec) do
    %{
      id: spec.id,
      name: spec.name,
      running?: false,
      enabled?: cache_enabled?(spec),
      bypass?: false,
      entry_count: nil,
      memory_used: nil,
      memory_total: nil,
      inspectable?: spec.inspectable?,
      clearable?: spec.clearable?,
      reloadable?: spec.reloadable?
    }
  end

  defp build_snapshot(%Spec{kind: :nebulex} = spec) do
    running? = running?(spec)
    info = if running?, do: nebulex_info(spec), else: %{}
    server = info[:server] || %{}
    bypass? = running? and bypass_adapter?(info)
    adapter = resolve_adapter(spec, server, bypass?)
    memory = info[:memory] || %{}
    live? = running? and not bypass?

    {namespaces, entries_supported?, scan_truncated?} =
      snapshot_namespaces(spec, live?)

    %{
      spec: spec,
      node: node(),
      cluster_size: length(Node.list()) + 1,
      cluster_wide?: cluster_wide_adapter?(adapter),
      running?: running?,
      enabled?: cache_enabled?(spec),
      bypass?: bypass?,
      adapter: adapter,
      topology: topology_label(adapter),
      entry_count: snapshot_entry_count(spec, running?, bypass?),
      memory_used: memory[:used],
      memory_total: memory[:total],
      stats: normalize_stats(info[:stats]),
      reload_ms: nil,
      namespaces: namespaces,
      entries_supported?: entries_supported?,
      scan_truncated?: scan_truncated?
    }
  end

  defp build_snapshot(%Spec{kind: :custom, module: mod} = spec) do
    summary = summary(spec)

    {keys, truncated?} =
      if summary.running? and spec.inspectable?, do: adapter_keys(spec), else: {[], false}

    Map.merge(summary, %{
      spec: spec,
      node: node(),
      cluster_size: 1,
      cluster_wide?: false,
      adapter: mod,
      topology: "Custom adapter",
      stats: nil,
      reload_ms: nil,
      namespaces: count_namespaces(spec, keys),
      entries_supported?: summary.running? and spec.inspectable?,
      scan_truncated?: truncated?
    })
  end

  defp build_snapshot(%Spec{kind: :settings, module: mod} = spec) do
    info = mod.info()
    keys = if info.running?, do: Enum.map(mod.all(), &elem(&1, 0)), else: []

    %{
      spec: spec,
      node: node(),
      cluster_size: length(Node.list()) + 1,
      cluster_wide?: true,
      running?: info.running?,
      enabled?: true,
      bypass?: false,
      adapter: :ets,
      topology: "Local ETS with PubSub sync and DB reload",
      entry_count: info.entry_count,
      memory_used: info.memory_bytes,
      memory_total: nil,
      stats: nil,
      reload_ms: info.reload_ms,
      namespaces: count_namespaces(spec, keys),
      entries_supported?: info.running? and spec.inspectable?,
      scan_truncated?: false
    }
  end

  defp snapshot_entry_count(_spec, false, _bypass?), do: nil
  defp snapshot_entry_count(_spec, true, true), do: 0
  defp snapshot_entry_count(spec, true, false), do: nebulex_count(spec)

  defp snapshot_namespaces(spec, false), do: {empty_namespaces(spec), false, false}

  defp snapshot_namespaces(spec, true) do
    case scan_nebulex_keys(spec, @max_scan_entries) do
      {:ok, keys, truncated?} -> {count_namespaces(spec, keys), spec.inspectable?, truncated?}
      :error -> {empty_namespaces(spec), false, false}
    end
  end

  defp do_list_entries(%Spec{kind: :nebulex} = spec, opts) do
    cond do
      not running?(spec) ->
        {:error, :unavailable}

      bypass_adapter?(nebulex_info(spec)) ->
        {:ok, %{entries: [], total_matched: 0, scan_truncated?: false}}

      true ->
        list_live_nebulex_entries(spec, opts)
    end
  end

  defp do_list_entries(%Spec{module: mod} = spec, opts) do
    if mod.info().running? do
      {keys, truncated?} = adapter_keys(spec)
      {entries, total_matched} = filter_and_page_keys(spec, keys, opts)
      {:ok, %{entries: entries, total_matched: total_matched, scan_truncated?: truncated?}}
    else
      {:error, :unavailable}
    end
  end

  defp adapter_keys(%Spec{kind: :settings, module: mod}),
    do: {Enum.map(mod.all(), &elem(&1, 0)), false}

  defp adapter_keys(%Spec{kind: :custom, module: mod}) do
    keys = mod.keys(@max_scan_entries + 1)
    {Enum.take(keys, @max_scan_entries), length(keys) > @max_scan_entries}
  end

  defp list_live_nebulex_entries(spec, opts) do
    case scan_nebulex_keys(spec, @max_scan_entries) do
      {:ok, keys, truncated?} ->
        {entries, total_matched} = filter_and_page_keys(spec, keys, opts)
        entries = attach_nebulex_ttls(spec, entries)
        {:ok, %{entries: entries, total_matched: total_matched, scan_truncated?: truncated?}}

      :error ->
        {:error, :unavailable}
    end
  end

  defp filter_and_page_keys(spec, keys, opts) do
    namespace_filter = normalize_filter(Keyword.get(opts, :namespace))
    query = opts |> Keyword.get(:query, "") |> to_string() |> String.trim() |> String.downcase()
    limit = opts |> Keyword.get(:limit, @default_limit) |> clamp_limit()

    matched =
      keys
      |> Enum.reduce([], &maybe_collect_key(&1, spec, namespace_filter, query, &2))
      |> Enum.sort_by(&elem(&1, 0))

    total_matched = length(matched)

    entries =
      matched
      |> Enum.take(limit)
      |> Enum.map(fn {key_display, key, ns_id, ns_label} ->
        %{
          id: key_id(key),
          key: key,
          key_display: key_display,
          namespace_id: ns_id,
          namespace_label: ns_label,
          ttl_ms: nil,
          deletable?: spec.clearable?
        }
      end)

    {entries, total_matched}
  end

  defp maybe_collect_key(key, spec, namespace_filter, query, acc) do
    {ns_id, ns_label} = classify_key(spec, key)

    with true <- matches_namespace_filter?(ns_id, namespace_filter),
         key_display = format_key(key),
         true <- matches_query?(key_display, query) do
      [{key_display, key, ns_id, ns_label} | acc]
    else
      false -> acc
    end
  end

  defp attach_nebulex_ttls(spec, entries) do
    with_cache(spec, fn ->
      Enum.map(entries, &%{&1 | ttl_ms: fetch_nebulex_ttl(spec.module, &1.key)})
    end)
  end

  defp do_inspect_entry(%Spec{kind: :nebulex} = spec, key) do
    if running?(spec) do
      with_cache(spec, fn -> inspect_live_nebulex_entry(spec, key) end)
    else
      {:error, :unavailable}
    end
  end

  defp do_inspect_entry(%Spec{module: mod} = spec, key) do
    if mod.info().running? do
      case mod.fetch(key) do
        {:ok, value} -> {:ok, build_entry_detail(spec, key, value, nil)}
        :error -> {:error, :not_found}
      end
    else
      {:error, :unavailable}
    end
  end

  defp inspect_live_nebulex_entry(spec, key) do
    case safe_nebulex_fetch(spec.module, key) do
      {:ok, value} ->
        ttl_ms = fetch_nebulex_ttl(spec.module, key)
        {:ok, build_entry_detail(spec, key, value, ttl_ms)}

      :not_found ->
        {:error, :not_found}

      :error ->
        {:error, :unavailable}
    end
  end

  defp build_entry_detail(spec, key, value, ttl_ms) do
    {ns_id, ns_label, redact_values?} = classify_key_with_redaction(spec, key)
    size_bytes = :erlang.external_size(value)
    redact_keys = Enum.uniq(DebugLogRegistry.redact_keys() ++ spec.redact_keys)

    {value_formatted, redacted?} =
      if redact_values? or key_redacted?(spec, key, redact_keys) do
        {~s("[REDACTED]"), true}
      else
        sanitized = Sanitizer.sanitize(value, redact_keys)
        formatted = format_sanitized_value(sanitized)
        {formatted, contains_redacted?(sanitized)}
      end

    %{
      id: key_id(key),
      key_display: format_key(key),
      namespace_id: ns_id,
      namespace_label: ns_label,
      ttl_ms: ttl_ms,
      size_bytes: size_bytes,
      value_formatted: value_formatted,
      redacted?: redacted?,
      deletable?: spec.clearable?
    }
  end

  defp key_redacted?(%Spec{kind: :settings, redact_keys: patterns}, key, _) do
    case SettingsCatalog.fetch(key) do
      {:ok, setting} -> Setting.redacted?(setting) or matches_redact_key?(key, patterns)
      :error -> matches_redact_key?(key, patterns)
    end
  end

  defp key_redacted?(_, key, all_keys), do: matches_redact_key?(key, all_keys)

  defp matches_redact_key?(key, redact_keys) do
    normalized_patterns =
      redact_keys
      |> Enum.map(&normalize_redact_token/1)
      |> Enum.reject(&(&1 == ""))

    normalized_key = key |> format_key() |> normalize_redact_token()
    Enum.any?(normalized_patterns, &String.contains?(normalized_key, &1))
  end

  defp normalize_redact_token(token) do
    token |> to_string() |> String.downcase() |> String.replace(["-", "_"], "")
  end

  defp format_sanitized_value(sanitized) do
    encoded =
      case Jason.encode(sanitized, pretty: true) do
        {:ok, json} -> json
        {:error, _reason} -> inspect(sanitized, pretty: true, limit: 100)
      end

    truncate_string(encoded, @max_value_bytes)
  end

  defp contains_redacted?("[REDACTED]"), do: true
  defp contains_redacted?(%{} = map), do: Enum.any?(map, fn {_k, v} -> contains_redacted?(v) end)
  defp contains_redacted?(list) when is_list(list), do: Enum.any?(list, &contains_redacted?/1)
  defp contains_redacted?(_other), do: false

  defp do_delete_entry(%Spec{kind: :nebulex} = spec, key) do
    if running?(spec) do
      with_cache(spec, fn -> delete_nebulex_key(spec.module, key) end)
    else
      {:error, :unavailable}
    end
  end

  defp do_delete_entry(%Spec{kind: :custom, module: mod}, key), do: mod.delete(key)
  defp do_delete_entry(_spec, _key), do: {:error, :not_supported}

  defp delete_nebulex_key(mod, key) do
    case mod.delete(key) do
      :ok -> :ok
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    UndefinedFunctionError -> {:error, :unavailable}
    ArgumentError -> {:error, :unavailable}
    Nebulex.CacheNotFoundError -> {:error, :unavailable}
  end

  defp do_clear_namespace(%Spec{kind: :nebulex} = spec, namespace_id) do
    cond do
      fanout_cluster?(spec) ->
        delete_opts = fanout_delete_opts(spec)
        run_cluster_rpc(:clear_namespace_node, [spec.id, namespace_id, delete_opts])

      running?(spec) ->
        with_cache(spec, fn -> clear_nebulex_namespace_local(spec, namespace_id, []) end)

      true ->
        {:error, :unavailable}
    end
  end

  defp do_clear_namespace(%Spec{kind: :custom, module: mod}, namespace_id),
    do: mod.clear_namespace(namespace_id)

  defp do_clear_namespace(_spec, _namespace_id), do: {:error, :not_supported}

  defp clear_nebulex_namespace_local(spec, namespace_id, delete_opts) do
    case spec.module.stream([select: :key], max_entries: @stream_page_size, telemetry: false) do
      {:ok, stream} ->
        keys =
          stream
          |> Stream.filter(&(elem(classify_key(spec, &1), 0) == namespace_id))
          |> Enum.to_list()

        keys
        |> Enum.chunk_every(@delete_chunk_size)
        |> Enum.reduce_while({:ok, 0}, &delete_key_chunk(spec.module, &1, delete_opts, &2))

      {:error, _reason} ->
        {:error, :unavailable}
    end
  rescue
    UndefinedFunctionError -> {:error, :unavailable}
    ArgumentError -> {:error, :unavailable}
    Nebulex.CacheNotFoundError -> {:error, :unavailable}
  end

  defp delete_key_chunk(mod, chunk, delete_opts, {:ok, acc}) do
    case mod.delete_all([in: chunk], delete_opts) do
      {:ok, count} when is_integer(count) -> {:cont, {:ok, acc + count}}
      _other -> {:halt, {:error, :unavailable}}
    end
  end

  defp do_flush_cache(%Spec{kind: :nebulex} = spec) do
    cond do
      fanout_cluster?(spec) ->
        delete_opts = fanout_delete_opts(spec)
        run_cluster_rpc(:flush_cache_node, [spec.id, delete_opts])

      running?(spec) ->
        with_cache(spec, fn -> flush_nebulex_cache_local(spec.module, []) end)

      true ->
        {:error, :unavailable}
    end
  end

  defp do_flush_cache(%Spec{kind: :custom, module: mod}), do: mod.flush()
  defp do_flush_cache(_spec), do: {:error, :not_supported}

  defp flush_nebulex_cache_local(mod, delete_opts) do
    case mod.delete_all([], delete_opts) do
      {:ok, count} when is_integer(count) -> {:ok, count}
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    UndefinedFunctionError -> {:error, :unavailable}
    ArgumentError -> {:error, :unavailable}
    Nebulex.CacheNotFoundError -> {:error, :unavailable}
  end

  defp fanout_cluster?(%Spec{kind: :nebulex, dynamic_name: pid}) when is_pid(pid), do: false

  defp fanout_cluster?(%Spec{kind: :nebulex} = spec) do
    Node.list() != [] and
      nebulex_adapter(spec) in [Nebulex.Adapters.Coherent, Nebulex.Adapters.Replicated] and
      match?({:ok, _}, Catalog.fetch(spec.id))
  end

  defp fanout_delete_opts(%Spec{module: GoodBase.Cache}),
    do: [telemetry_metadata: %{broadcast: false}]

  defp fanout_delete_opts(%Spec{} = spec) do
    case nebulex_adapter(spec) do
      Nebulex.Adapters.Coherent -> [telemetry: false]
      _other -> []
    end
  end

  defp run_cluster_rpc(fun, args) do
    nodes = [node() | Node.list()]

    nodes
    |> :erpc.multicall(__MODULE__, fun, args, @cluster_rpc_timeout_ms)
    |> Enum.zip(nodes)
    |> Enum.reduce_while({:ok, 0}, fn
      {{:ok, {:ok, count}}, _peer}, {:ok, acc} when is_integer(count) ->
        {:cont, {:ok, acc + count}}

      {failure, peer}, _acc ->
        Logger.warning(
          "GoodBase.Caches.#{fun} failed on node #{inspect(peer)}: #{inspect(failure)}"
        )

        {:halt, {:error, :unavailable}}
    end)
  end

  defp do_reload_cache(%Spec{kind: :settings, module: mod}), do: mod.reload()
  defp do_reload_cache(%Spec{kind: :custom, module: mod}), do: mod.reload()
  defp do_reload_cache(_spec), do: {:error, :not_supported}

  defp with_cache(%Spec{dynamic_name: nil}, fun), do: fun.()

  defp with_cache(%Spec{module: mod, dynamic_name: name}, fun) do
    mod.with_dynamic_cache(name, fun)
  end

  defp running?(%Spec{kind: :nebulex, dynamic_name: nil, module: mod}),
    do: Process.whereis(mod) != nil

  defp running?(%Spec{kind: :nebulex, dynamic_name: pid}) when is_pid(pid),
    do: Process.alive?(pid)

  defp running?(%Spec{kind: :nebulex, dynamic_name: name}) when is_atom(name),
    do: Process.whereis(name) != nil

  defp nebulex_info(spec) do
    with_cache(spec, fn ->
      case spec.module.info(:all, telemetry: false) do
        {:ok, %{} = info} -> info
        _other -> %{}
      end
    end)
  rescue
    UndefinedFunctionError -> %{}
    ArgumentError -> %{}
    Nebulex.CacheNotFoundError -> %{}
  end

  defp nebulex_count(spec) do
    with_cache(spec, fn ->
      case spec.module.count_all([], telemetry: false) do
        {:ok, count} when is_integer(count) -> count
        _other -> nil
      end
    end)
  rescue
    UndefinedFunctionError -> nil
    ArgumentError -> nil
    Nebulex.CacheNotFoundError -> nil
  end

  defp scan_nebulex_keys(spec, max_entries) do
    with_cache(spec, fn ->
      case spec.module.stream([select: :key], max_entries: @stream_page_size, telemetry: false) do
        {:ok, stream} -> take_bounded_keys(stream, max_entries)
        {:error, _reason} -> :error
      end
    end)
  rescue
    UndefinedFunctionError -> :error
    ArgumentError -> :error
    Nebulex.CacheNotFoundError -> :error
  end

  defp take_bounded_keys(stream, max_entries) do
    keys = Enum.take(stream, max_entries + 1)

    if length(keys) > max_entries do
      {:ok, Enum.take(keys, max_entries), true}
    else
      {:ok, keys, false}
    end
  end

  defp safe_nebulex_fetch(mod, key) do
    case mod.fetch(key, telemetry: false) do
      {:ok, value} -> {:ok, value}
      {:error, %Nebulex.KeyError{}} -> :not_found
      {:error, _reason} -> :error
    end
  rescue
    UndefinedFunctionError -> :error
    ArgumentError -> :error
    Nebulex.CacheNotFoundError -> :error
  end

  defp fetch_nebulex_ttl(mod, key) do
    case mod.ttl(key, telemetry: false) do
      {:ok, ttl} -> ttl
      {:error, _reason} -> nil
    end
  rescue
    UndefinedFunctionError -> nil
    ArgumentError -> nil
    Nebulex.CacheNotFoundError -> nil
  end

  defp nebulex_adapter(%Spec{module: mod}) do
    if function_exported?(mod, :__adapter__, 0), do: mod.__adapter__(), else: nil
  end

  defp bypass_adapter?(%{server: %{cache_adapter: Nebulex.Adapters.Nil}}), do: true
  defp bypass_adapter?(_info), do: false

  defp resolve_adapter(_spec, _server, true), do: Nebulex.Adapters.Nil

  defp resolve_adapter(%Spec{} = spec, server, false) do
    nebulex_adapter(spec) || server[:cache_adapter]
  end

  defp cluster_wide_adapter?(adapter)
       when adapter in [
              Nebulex.Adapters.Coherent,
              Nebulex.Adapters.Replicated,
              Nebulex.Adapters.Partitioned
            ],
       do: true

  defp cluster_wide_adapter?(_adapter), do: false

  defp topology_label(Nebulex.Adapters.Coherent), do: "Local ETS with PubSub invalidation"
  defp topology_label(Nebulex.Adapters.Replicated), do: "Replicated across cluster nodes"
  defp topology_label(Nebulex.Adapters.Local), do: "Local ETS (single node)"
  defp topology_label(Nebulex.Adapters.Partitioned), do: "Partitioned across cluster nodes"
  defp topology_label(Nebulex.Adapters.Multilevel), do: "Multi-level cache"
  defp topology_label(Nebulex.Adapters.Nil), do: "Bypass mode (no storage)"
  defp topology_label(nil), do: "Unavailable"
  defp topology_label(adapter), do: inspect(adapter)

  defp normalize_stats(%{} = raw) do
    hits = Map.get(raw, :hits, 0)
    misses = Map.get(raw, :misses, 0)
    total = hits + misses

    hit_rate =
      if total > 0 do
        Float.round(hits / total * 100, 1)
      else
        nil
      end

    %{
      hits: hits,
      misses: misses,
      hit_rate: hit_rate,
      writes: Map.get(raw, :writes, 0),
      updates: Map.get(raw, :updates, 0),
      deletions: Map.get(raw, :deletions, 0),
      evictions: Map.get(raw, :evictions, 0),
      expirations: Map.get(raw, :expirations, 0)
    }
  end

  defp normalize_stats(_other), do: nil

  defp empty_namespaces(%Spec{} = spec) do
    Enum.map(spec.namespaces, fn ns ->
      %{
        id: ns.id,
        label: ns.label,
        description: ns.description,
        count: 0,
        clearable?: spec.clearable?
      }
    end)
  end

  defp count_namespaces(%Spec{} = spec, keys) do
    counts =
      Enum.reduce(keys, %{}, fn key, acc ->
        {ns_id, _label} = classify_key(spec, key)
        Map.update(acc, ns_id, 1, &(&1 + 1))
      end)

    declared =
      Enum.map(spec.namespaces, fn ns ->
        %{
          id: ns.id,
          label: ns.label,
          description: ns.description,
          count: Map.get(counts, ns.id, 0),
          clearable?: spec.clearable?
        }
      end)

    case Map.get(counts, @other_namespace_id, 0) do
      0 ->
        declared

      other_count ->
        declared ++
          [
            %{
              id: @other_namespace_id,
              label: @other_namespace_label,
              description: "Entries that do not match a registered namespace",
              count: other_count,
              clearable?: spec.clearable?
            }
          ]
    end
  end

  defp classify_key(%Spec{namespaces: namespaces}, key) do
    case Enum.find(namespaces, &Namespace.matches?(&1, key)) do
      %Namespace{id: id, label: label} -> {id, label}
      nil -> {@other_namespace_id, @other_namespace_label}
    end
  end

  defp classify_key_with_redaction(%Spec{namespaces: namespaces}, key) do
    case Enum.find(namespaces, &Namespace.matches?(&1, key)) do
      %Namespace{id: id, label: label, redact_values?: redact?} -> {id, label, redact?}
      nil -> {@other_namespace_id, @other_namespace_label, false}
    end
  end

  defp key_id(key) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(key))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 24)
  end

  defp resolve_spec(%Spec{} = spec), do: {:ok, spec}

  defp resolve_spec(id) when is_binary(id) do
    case Catalog.fetch(id) do
      {:ok, spec} -> {:ok, spec}
      :error -> {:error, :not_found}
    end
  end

  defp resolve_spec(_other), do: {:error, :not_found}

  defp ensure_inspectable(%Spec{inspectable?: true}), do: :ok
  defp ensure_inspectable(%Spec{inspectable?: false}), do: {:error, :not_inspectable}

  defp ensure_inspectable_for_delete(%Spec{inspectable?: true}), do: :ok
  defp ensure_inspectable_for_delete(%Spec{inspectable?: false}), do: {:error, :not_supported}

  defp ensure_clearable(%Spec{clearable?: true}), do: :ok
  defp ensure_clearable(%Spec{clearable?: false}), do: {:error, :not_supported}

  defp ensure_reloadable(%Spec{reloadable?: true}), do: :ok
  defp ensure_reloadable(%Spec{reloadable?: false}), do: {:error, :not_supported}

  defp validate_namespace_id(_spec, @other_namespace_id), do: :ok

  defp validate_namespace_id(%Spec{namespaces: namespaces}, id) do
    if Enum.any?(namespaces, &(&1.id == id)), do: :ok, else: {:error, :not_found}
  end

  defp cache_enabled?(%Spec{enabled_fn: fun}) when is_function(fun, 0), do: fun.() == true

  defp cache_enabled?(%Spec{enabled_fn: {mod, fun}}) when is_atom(mod) and is_atom(fun),
    do: apply(mod, fun, []) == true

  defp cache_enabled?(_spec), do: true

  defp guard_superadmin(%Scope{impersonator: nil, user: %User{id: id, superadmin: true}}) do
    if Repo.exists?(from u in User, where: u.id == ^id and u.superadmin),
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp guard_superadmin(_scope), do: {:error, :unauthorized}

  defp normalize_filter(nil), do: nil
  defp normalize_filter(""), do: nil
  defp normalize_filter(value) when is_binary(value), do: value
  defp normalize_filter(_other), do: nil

  defp matches_namespace_filter?(_ns_id, nil), do: true
  defp matches_namespace_filter?(ns_id, filter), do: ns_id == filter

  defp matches_query?(_key_display, ""), do: true

  defp matches_query?(key_display, query),
    do: String.contains?(String.downcase(key_display), query)

  defp clamp_limit(n) when is_integer(n) and n > 0, do: min(n, @max_limit)
  defp clamp_limit(_other), do: @default_limit

  defp truncate_string(str, max_bytes) when byte_size(str) <= max_bytes, do: str

  defp truncate_string(str, max_bytes) do
    str
    |> String.slice(0, max_bytes)
    |> Kernel.<>("…")
  end
end
