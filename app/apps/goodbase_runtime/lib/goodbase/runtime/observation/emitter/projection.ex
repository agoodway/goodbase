defmodule GoodBase.Runtime.Observation.Emitter.Projection do
  @moduledoc "Closed telemetry vocabulary and scalar projections for local-v1."

  alias GoodBase.Runtime.Diagnostics.Enrichment.Sources
  alias GoodBase.Runtime.Diagnostics.{Equality, Render}
  alias GoodBase.Runtime.Observation.{Jobs, Repo, Schema}

  @audit [:goodbase, :audit, :logged]
  @notify [:goodbase, :notifications, :notify, :stop]
  @domains %{
    @audit => "audit.logged",
    @notify => "notifications.notify",
    [:goodbase, :accounts, :account_created] => "accounts.account_created"
  }
  @view "GoodBaseWeb.AccountSettingsLive"
  @component "GoodBaseWeb.AccountUserFormComponent"
  @views MapSet.new([@view, "GoodBaseWeb.AccountUsersLive"])
  @defaults %{
    {"domain.event", "action"} => MapSet.new(["account.settings_updated"]),
    {"lv.event", "event", @view} => MapSet.new(~w(save validate)),
    {"lv.event", "view"} => MapSet.new([@view]),
    {"lv.mount", "view"} => MapSet.new([@view]),
    {"lv.params", "view"} => MapSet.new([@view]),
    {"lv.component_event", "view"} => @views,
    {"lv.component_event", "component"} => MapSet.new([@component]),
    {"lv.component_event", "event", @component} => MapSet.new(~w(save validate)),
    {"lv.render", "view"} => @views,
    {"lv.render", "component"} => MapSet.new([@component]),
    {"lv.component_update", "view"} => @views,
    {"lv.component_update", "component"} => MapSet.new([@component])
  }

  @doc "Checks the trusted registrations and caches the epoch clock anchor."
  @spec config(keyword(), map()) :: {:ok, map()} | :error
  def config(opts, ingress) do
    extra = Keyword.get(opts, :domains, %{})
    domains = Map.merge(@domains, extra)

    labels =
      Map.merge(@defaults, Keyword.get(opts, :labels, %{}), fn _, a, b -> MapSet.union(a, b) end)

    labels = Map.put(labels, {"domain.event", "name"}, MapSet.new(Map.values(domains)))

    if valid_callbacks?(opts) and valid_domains?(extra, domains) and
         Enum.all?(labels, &valid_slot?/1) and
         Schema.id?(ingress.epoch, "ep_") and is_integer(ingress.origin_native) do
      jobs = if opts[:jobs], do: %Jobs{} = opts[:jobs].(ingress.epoch)

      {repo, equality} = repo(opts[:repo], ingress.epoch)

      {:ok,
       %{
         generation: make_ref(),
         view_generation: make_ref(),
         ingress: ingress,
         store: opts[:store],
         anchor_us: DateTime.to_unix(ingress.anchor_utc, :microsecond),
         domains: domains,
         jobs: jobs,
         labels: if(jobs, do: Map.merge(labels, Jobs.labels()), else: labels),
         repo: repo,
         equality: equality,
         render: if(opts[:render], do: Render.callbacks(labels), else: %{}),
         sources: Sources.new(opts[:source_entries]),
         mount_start: opts[:mount_start],
         mount_stop: opts[:mount_stop],
         claim: opts[:claim]
       }}
    else
      :error
    end
  end

  defp repo(:local_equality, epoch) do
    policy = Equality.enable_local(epoch)
    {&Repo.project(&1, &2, policy), policy}
  end

  defp repo(callback, _), do: {callback, :disabled}

  defp valid_callbacks?(opts) do
    callbacks = [jobs: 1, claim: 1, mount_start: 1, mount_stop: 4]

    opts[:render] in [nil, true, false] and
      (opts[:repo] in [nil, :local_equality] or is_function(opts[:repo], 2)) and
      Enum.all?(callbacks, fn {key, arity} ->
        is_nil(opts[key]) or is_function(opts[key], arity)
      end) and
      is_nil(opts[:mount_start]) == is_nil(opts[:mount_stop])
  end

  defp valid_domains?(extra, domains) do
    map_size(domains) <= 32 and map_size(domains) == map_size(extra) + map_size(@domains) and
      Enum.all?(extra, fn
        {[first | _] = name, _} ->
          first not in [:phoenix, :pgflow] and not reserved?(name) and
            Enum.all?(name, &is_atom/1)

        _ ->
          false
      end)
  end

  defp reserved?([:goodbase, family | _]), do: family in [:repo, :jobs]
  defp reserved?(_), do: false

  defp valid_slot?({slot, %MapSet{} = values}) do
    valid_key?(slot) and Enum.all?(values, &label?/1)
  end

  defp valid_slot?(_), do: false

  defp valid_key?({"http.request", "route"}), do: true
  defp valid_key?({"domain.event", key}), do: key in ["name", "action"]
  defp valid_key?({"db.query", "repo"}), do: true

  defp valid_key?({kind, "view"}),
    do: kind in ~w(lv.event lv.mount lv.params lv.component_event lv.render lv.component_update)

  defp valid_key?({kind, "component"}),
    do: kind in ~w(lv.component_event lv.render lv.component_update)

  defp valid_key?({kind, "event", target}),
    do: kind in ~w(lv.event lv.component_event) and label?(target) and target != "other"

  defp valid_key?(_), do: false

  defp label?(value), do: is_binary(value) and byte_size(value) in 1..96 and String.valid?(value)

  @doc "Custom domain names carry only their registered label."
  @spec domain(map(), [atom()], map(), map()) :: {map(), [binary()]}
  def domain(config, name, measurements, metadata) do
    attrs = %{"name" => Map.fetch!(config.domains, name)}

    case name do
      @audit -> label({attrs, []}, config, {"domain.event", "action"}, metadata[:action])
      @notify -> {number(attrs, "count", measurements[:count], 0..9_223_372_036_854_775_807), []}
      _ -> {attrs, []}
    end
  end

  @doc "Selects the matched template and method without reading path parameters."
  @spec http(map(), map()) :: {map(), [binary()]}
  def http(config, metadata) do
    method = Map.get(metadata.conn, :method)

    method =
      if method in ~w(GET HEAD POST PUT PATCH DELETE OPTIONS CONNECT TRACE),
        do: :binary.copy(method),
        else: "other"

    label({%{"method" => method}, []}, config, {"http.request", "route"}, metadata[:route])
  end

  @doc "Adds a known HTTP status to a terminal projection."
  @spec status(map(), map()) :: map()
  def status(attrs, %{conn: %{status: status}}), do: number(attrs, "status", status, 100..599)
  def status(attrs, _), do: attrs

  defp number(attrs, key, value, range) when is_integer(value) do
    if value in range, do: Map.put(attrs, key, value), else: attrs
  end

  defp number(attrs, _, _, _), do: attrs

  @doc "Resolves an event name under the specific view or component vocabulary."
  @spec live(map(), binary(), map()) :: {map(), [binary()]}
  def live(config, kind, %{socket: socket} = metadata) do
    attrs = %{"connected" => is_pid(socket.transport_pid)}
    view = label({attrs, []}, config, {kind, "view"}, module(socket.view))

    case kind do
      "lv.component_event" ->
        component = label(view, config, {kind, "component"}, module(metadata[:component]))
        event(component, config, kind, "component", metadata[:event])

      "lv.event" ->
        event(view, config, kind, "view", metadata[:event])

      _ ->
        view
    end
  end

  defp module(value) when is_atom(value),
    do: String.replace_prefix(Atom.to_string(value), "Elixir.", "")

  defp module(_), do: nil

  defp event({attrs, _} = pair, config, kind, key, value) do
    label(pair, config, {kind, "event", attrs[key]}, value)
  end

  defp label({attrs, flags}, config, slot, value) do
    key = elem(slot, 1)

    cond do
      is_binary(value) and byte_size(value) > 96 ->
        {attrs, Enum.uniq(["label_oversize" | flags])}

      is_binary(value) and MapSet.member?(Map.get(config.labels, slot, MapSet.new()), value) ->
        {Map.put(attrs, key, :binary.copy(value)), flags}

      true ->
        {Map.put(attrs, key, "other"), Enum.uniq(["redacted" | flags])}
    end
  end
end
