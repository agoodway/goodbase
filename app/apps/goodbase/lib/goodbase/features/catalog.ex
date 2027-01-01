defmodule GoodBase.Features.Catalog do
  @moduledoc """
  Combines every `GoodBase.Features.Source`: entries under
  `config :goodbase, :extra_feature_sources` (upstream and optional apps,
  product apps), then `:feature_source` plugin registrations.

  Each unit and feature says who owns it in `plugin`: `nil` for the host, or
  the ID of the plugin that registered it. A plugin's feature and unit IDs
  start with its ID, such as `goodbase.crm.contacts.create`. Its units may
  still name any operation, such as Goodbase's `members.invite`.

  The host's operations are observed first, then each plugin's, in the
  plugin catalog's order: by plugin ID, a plugin after the plugins it
  requires. Operations past the limit go to
  `over_limit`, in that order. That is a problem only when the host's own
  operations pass the limit; a plugin's never are.

  Each mistake becomes a problem that names its source and the fix. In
  strict mode, the default in development and test, `build/1` raises them
  all at once. Otherwise it skips the bad entry and keeps the problem in
  `problems` for an admin page. A bad source skips the source, a bad unit
  skips the unit.
  """

  require Logger

  alias GoodBase.{DomainExtensions, Instrumentation, Plugins}
  alias GoodBase.Features.Source
  alias GoodBase.Plugins.Registration

  @limit 32
  @outcomes [:success, :accepted, :invalid, :rejected, :cancelled]
  @faults [:failed, :unknown, :exception]
  @unit_keys [:id, :name, :operations, :routes, :outcomes, :entrypoints]
  @max_revision 2_147_483_647
  @name ~r/\A[a-z0-9_]+(\.[a-z0-9_]+)*\z/
  @event ~r/\A[A-Za-z0-9][A-Za-z0-9_.\-]{0,95}\z/

  @type key :: {String.t(), pos_integer()}
  @typedoc "A source module and where it was registered, with its plugin's ID and app for a plugin."
  @type source ::
          {String.t(), module()} | {String.t(), module(), %{id: String.t(), app: atom()}}
  @type unit :: %{
          id: String.t(),
          name: String.t(),
          feature: String.t(),
          plugin: String.t() | nil,
          source: String.t(),
          operations: [key(), ...],
          routes: [String.t()],
          outcomes: %{optional(Source.outcome()) => String.t()},
          entrypoints: [Source.entrypoint()]
        }
  @type problem :: %{
          source: String.t(),
          message: String.t(),
          entry: String.t() | nil,
          plugin: String.t() | nil
        }
  @type t :: %__MODULE__{
          features: [
            %{id: String.t(), plugin: String.t() | nil, source: String.t(), units: [String.t()]}
          ],
          units: [unit()],
          plugins: %{optional(String.t()) => atom()},
          observed: %{optional(key()) => non_neg_integer()},
          over_limit: [key()],
          counts: module() | nil,
          problems: [problem()]
        }

  defstruct features: [],
            units: [],
            plugins: %{},
            observed: %{},
            over_limit: [],
            counts: nil,
            problems: []

  @doc "The most operations observed at once."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc "Outcomes a unit can declare, in display order."
  @spec outcomes() :: [Source.outcome()]
  def outcomes, do: @outcomes

  @doc """
  Builds the catalog from the configured sources. Options: `:sources`, a list
  of `t:source/0` to use instead of configuration, and `:observe`,
  `:counts` and `:strict`, which default to `config :goodbase, GoodBase.Features`.
  """
  @spec build(keyword()) :: t()
  def build(opts \\ []) do
    {config, problems} = config()
    strict? = Keyword.get(opts, :strict, Keyword.get(config, :strict, false))

    catalog =
      guard(
        fn -> build(opts, config, problems) end,
        &%{
          state()
          | problems:
              problems ++
                [
                  problem(
                    "GoodBase.Features.Catalog",
                    "failed, so no unit is listed: #{&1}. Report this as a Goodbase bug",
                    nil
                  )
                ]
        }
      )

    report!(catalog, strict?)
  end

  defp build(opts, config, problems) do
    observe = Keyword.get(opts, :observe, Keyword.get(config, :observe, %{}))
    counts = Keyword.get(opts, :counts, Keyword.get(config, :counts))

    {sources, found} =
      guard(
        fn -> opts |> Keyword.get_lazy(:sources, &sources/0) |> origins() end,
        &{[], [problem("feature sources", "could not be listed: #{&1}", nil)]}
      )

    sources
    |> Enum.reduce(%{state() | problems: Enum.reverse(problems ++ found)}, &add_source/2)
    |> finish(observe)
    |> counts(counts)
  end

  defp config do
    config = Application.get_env(:goodbase, GoodBase.Features, [])

    if Keyword.keyword?(config) do
      {config, []}
    else
      {[],
       [
         problem(
           "config :goodbase, GoodBase.Features",
           "is #{inspect(config, limit: 5)}. Use a keyword list such as `observe: %{\"orders.checkout\" => false}`",
           nil
         )
       ]}
    end
  end

  # Any error while reading a declaration becomes a problem, so it never stops boot.
  defp guard(fun, on_error) do
    fun.()
  catch
    kind, reason ->
      banner = Exception.format_banner(kind, reason, __STACKTRACE__)
      on_error.(banner |> String.replace_prefix("** ", "") |> String.slice(0, 300))
  end

  @doc "Finds a unit by id."
  @spec fetch_unit(t(), String.t()) :: {:ok, unit()} | :error
  def fetch_unit(%__MODULE__{units: units}, id) do
    case Enum.find(units, &(&1.id == id)) do
      nil -> :error
      unit -> {:ok, unit}
    end
  end

  @doc """
  Configured sources, then plugin sources in the plugin catalog's order,
  each with where it was registered. A plugin source also names its
  plugin and app.
  """
  @spec sources() :: [source() | {String.t(), {:invalid_registry, term()}}]
  def sources do
    entries = Application.get_env(:goodbase, :extra_feature_sources, [])

    configured =
      if Keyword.keyword?(entries),
        do: configured(entries),
        else: [{"config :goodbase, :extra_feature_sources", {:invalid_registry, entries}}]

    catalog = Plugins.current()

    plugins =
      for row <- Registration.list(catalog, :feature_source),
          DomainExtensions.enabled?(row),
          do:
            {"plugin #{row.plugin_id} feature_source #{row.key}", row.options.module,
             %{id: row.plugin_id, app: catalog.by_id[row.plugin_id].app}}

    configured ++ plugins
  end

  defp configured(entries) do
    for {key, value} <- entries,
        module <- List.wrap(value),
        module not in [nil, false],
        do: {"config :goodbase, :extra_feature_sources, #{key}:", module}
  end

  defp state, do: %__MODULE__{}

  defp origins(entries) do
    Enum.reduce(entries, {[], []}, fn
      {origin, {:invalid_registry, value}}, {ok, problems} ->
        {ok,
         [
           problem(
             origin,
             "must be a keyword list such as `my_app: MyApp.Features.Orders`",
             value
           )
           | problems
         ]}

      {origin, module}, {ok, problems} when is_binary(origin) ->
        {[{origin, module, nil} | ok], problems}

      {origin, module, %{id: id, app: app} = plugin}, {ok, problems}
      when is_binary(origin) and is_binary(id) and is_atom(app) ->
        {[{origin, module, plugin} | ok], problems}
    end)
    |> then(fn {ok, problems} -> {Enum.reverse(ok), problems} end)
  end

  defp add_source({origin, module, plugin}, catalog) do
    owner = %{label: "#{inspect(module)} (#{origin})", plugin: plugin && plugin.id}
    catalog = if plugin, do: put_in(catalog.plugins[plugin.id], plugin.app), else: catalog

    guard(
      fn -> add_feature(module, owner, catalog) end,
      &add_problem(
        catalog,
        owner,
        "could not be read: #{&1}. Make feature/0 return the map the GoodBase.Features.Source docs show, without depending on running processes",
        nil
      )
    )
  end

  defp add_feature(module, owner, catalog) do
    with :ok <- loadable(module),
         {:ok, id, units} <- feature_shape(module.feature()),
         :ok <- owned(owner, "feature", id),
         :ok <- unique_feature(catalog, id) do
      {ids, catalog} = Enum.reduce(units, {[], catalog}, &add_unit(&1, &2, id, owner))

      feature = %{id: id, plugin: owner.plugin, source: owner.label, units: Enum.reverse(ids)}
      %{catalog | features: [feature | catalog.features]}
    else
      {:error, message} -> add_problem(catalog, owner, message, nil)
    end
  end

  defp add_unit(entry, {ids, catalog}, feature, owner) do
    result =
      guard(
        fn -> unit(entry, feature, owner, catalog) end,
        &{:error,
         "unit could not be read: #{&1}. Make it a map with id, name, operations and outcomes as the GoodBase.Features.Source docs show"}
      )

    case result do
      {:ok, unit} -> {[unit.id | ids], %{catalog | units: [unit | catalog.units]}}
      {:error, message} -> {ids, add_problem(catalog, owner, message, entry)}
    end
  end

  # A plugin's IDs start with its plugin ID, so they never collide with a
  # product's or another plugin's.
  defp owned(%{plugin: nil}, _kind, _id), do: :ok

  defp owned(%{plugin: plugin}, kind, id) do
    cond do
      id == plugin or String.starts_with?(id, plugin <> ".") ->
        :ok

      not name?(plugin) ->
        {:error,
         "#{kind} #{inspect(id)} can't start with the plugin ID #{inspect(plugin)}, which has characters #{kind} IDs can't. Give the plugin an ID of lowercase letters, digits, underscores and dots"}

      true ->
        {:error,
         "#{kind} #{inspect(id)} must start with the plugin ID #{inspect(plugin <> ".")}. Rename it, such as #{inspect(plugin <> "." <> id)}"}
    end
  end

  defp loadable(module) do
    if is_atom(module) and Code.ensure_loaded?(module) and function_exported?(module, :feature, 0),
      do: :ok,
      else:
        {:error,
         "is not a GoodBase.Features.Source. Add `@behaviour GoodBase.Features.Source` and `feature/0`, or remove the registration"}
  end

  defp feature_shape(%{id: id, units: [_ | _] = units} = feature)
       when map_size(feature) == 2 do
    if name?(id),
      do: {:ok, id, units},
      else:
        {:error, "feature id #{inspect(id)} must be a lowercase dotted name such as \"orders\""}
  end

  defp feature_shape(other) do
    {:error,
     "feature/0 returned #{inspect(other, limit: 5)}. Return exactly `%{id: \"orders\", units: [...]}` with at least one unit"}
  end

  defp unique_feature(catalog, id) do
    if Enum.any?(catalog.features, &(&1.id == id)),
      do: {:error, "feature #{inspect(id)} is declared twice. Give each feature a unique id"},
      else: :ok
  end

  defp unit(%{} = entry, feature, owner, catalog) when not is_struct(entry) do
    with :ok <- unit_keys(entry),
         {:ok, id} <- unit_id(entry, catalog),
         :ok <- owned(owner, "unit", id),
         {:ok, name} <- unit_name(entry, id),
         {:ok, operations} <- operations(entry, id),
         {:ok, routes} <- routes(entry, id),
         {:ok, outcomes} <- outcomes(entry, id),
         {:ok, entrypoints} <- entrypoints(entry, id, catalog) do
      {:ok,
       %{
         id: id,
         name: name,
         feature: feature,
         plugin: owner.plugin,
         source: owner.label,
         operations: operations,
         routes: routes,
         outcomes: outcomes,
         entrypoints: entrypoints
       }}
    end
  end

  defp unit(_entry, _feature, _owner, _catalog) do
    {:error, "every unit must be a map with id, name, operations and outcomes"}
  end

  defp unit_keys(entry) do
    case Map.keys(entry) -- @unit_keys do
      [] ->
        missing = [:id, :name, :operations, :outcomes] -- Map.keys(entry)

        if missing == [],
          do: :ok,
          else: {:error, "unit #{inspect(entry[:id])} is missing #{keys(missing)}. Add it"}

      unknown ->
        {:error,
         "unit #{inspect(entry[:id])} has unknown #{keys(unknown)}. Use only #{keys(@unit_keys)}"}
    end
  end

  defp keys(list), do: Enum.map_join(list, ", ", &inspect/1)

  defp unit_id(%{id: id}, catalog) do
    cond do
      not name?(id) ->
        {:error,
         "unit id #{inspect(id)} must be a lowercase dotted name such as \"orders.checkout\""}

      Enum.any?(catalog.units, &(&1.id == id)) ->
        {:error, "unit #{inspect(id)} is declared twice. Give each unit a unique id"}

      true ->
        {:ok, id}
    end
  end

  defp unit_name(%{name: name}, id) do
    if text?(name),
      do: {:ok, name},
      else: {:error, "unit #{inspect(id)} needs a name such as \"Place an order\""}
  end

  defp operations(%{operations: [_ | _] = operations}, id) do
    keys = Enum.map(operations, &operation/1)

    cond do
      bad = Enum.find_index(keys, &(&1 == :error)) ->
        {:error,
         "unit #{inspect(id)} operation #{inspect(Enum.at(operations, bad))} is malformed. Use the name passed to Instrumentation.operation, such as \"orders.checkout\" or {\"orders.checkout\", 2}"}

      Enum.uniq(keys) != keys ->
        {:error, "unit #{inspect(id)} lists an operation twice. List each operation once"}

      true ->
        {:ok, keys}
    end
  end

  defp operations(_, id),
    do:
      {:error, "unit #{inspect(id)} needs at least one operation, first the one its tests check"}

  defp operation({name, revision})
       when is_integer(revision) and revision in 1..@max_revision,
       do: if(Instrumentation.operation_name?(name), do: {name, revision}, else: :error)

  defp operation(name), do: if(Instrumentation.operation_name?(name), do: {name, 1}, else: :error)

  defp routes(entry, id) do
    routes = Map.get(entry, :routes, [])

    if is_list(routes) and Enum.all?(routes, &route?/1) and Enum.uniq(routes) == routes,
      do: {:ok, routes},
      else:
        {:error,
         "unit #{inspect(id)} routes must be distinct paths such as \"/dashboard/accounts/:account_slug/checkout\""}
  end

  defp route?("/" <> _ = route), do: String.printable?(route) and not String.contains?(route, " ")
  defp route?(_), do: false

  # Only the shape is checked here. Runtime checks that each module is a
  # LiveView or component when a policy captures the unit.
  defp entrypoints(entry, id, catalog) do
    entrypoints = Map.get(entry, :entrypoints, [])

    cond do
      not (is_list(entrypoints) and Enum.all?(entrypoints, &entrypoint?/1)) ->
        {:error,
         "unit #{inspect(id)} entrypoints must be page events such as [{MyAppWeb.CheckoutLive, \"place\"}]: a LiveView or component module and the event that runs the unit"}

      Enum.uniq(entrypoints) != entrypoints ->
        {:error, "unit #{inspect(id)} lists an entry point twice. List each once"}

      owner = Enum.find(catalog.units, &Enum.any?(&1.entrypoints, fn e -> e in entrypoints end)) ->
        shared = Enum.find(entrypoints, &(&1 in owner.entrypoints))

        {:error,
         "unit #{inspect(id)} entry point #{inspect(shared)} is already unit #{inspect(owner.id)}'s. Give each page event to one unit"}

      true ->
        {:ok, entrypoints}
    end
  end

  defp entrypoint?({module, event}) when is_atom(module) and is_binary(event) do
    match?("Elixir." <> _, Atom.to_string(module)) and Regex.match?(@event, event)
  end

  defp entrypoint?(_), do: false

  defp outcomes(%{outcomes: outcomes}, id) when is_map(outcomes) and map_size(outcomes) > 0 do
    case Enum.find(outcomes, fn {k, v} -> k not in @outcomes or not text?(v) end) do
      nil ->
        {:ok, outcomes}

      {fault, _} when fault in @faults ->
        {:error,
         "unit #{inspect(id)} declares the fault #{inspect(fault)}. Remove it: faults always show as failures and need no test"}

      {outcome, text} when outcome in @outcomes ->
        {:error,
         "unit #{inspect(id)} outcome #{inspect(outcome)} is #{inspect(text)}. Say what must then be true, such as \"the order belongs to the account\""}

      {outcome, _} ->
        {:error,
         "unit #{inspect(id)} has unknown outcome #{inspect(outcome)}. Use #{keys(@outcomes)}"}
    end
  end

  defp outcomes(_, id) do
    {:error,
     "unit #{inspect(id)} needs outcomes mapped to what must then be true, such as %{success: \"the order belongs to the account\"}"}
  end

  defp text?(value), do: is_binary(value) and String.valid?(value) and String.trim(value) != ""

  defp name?(value), do: is_binary(value) and Regex.match?(@name, value)

  defp finish(catalog, observe) do
    catalog = %{
      catalog
      | features: Enum.reverse(catalog.features),
        units: Enum.reverse(catalog.units)
    }

    # The host's units come first, then each plugin's in installation order.
    {host, plugins} = Enum.split_with(catalog.units, &is_nil(&1.plugin))
    declared = for unit <- host ++ plugins, key <- unit.operations, uniq: true, do: key
    hosts = for unit <- host, key <- unit.operations, into: MapSet.new(), do: key
    {observe, catalog} = observe(observe, declared, catalog)
    wanted = Enum.filter(declared, fn {name, _} -> Map.get(observe, name, true) end)
    {kept, over} = Enum.split(wanted, @limit)
    own = Enum.count(wanted, &MapSet.member?(hosts, &1))

    catalog =
      if own <= @limit do
        catalog
      else
        add_problem(
          catalog,
          "config :goodbase, GoodBase.Features",
          "#{own} of the host's operations are observed, more than the limit of #{@limit}. #{over |> Enum.filter(&MapSet.member?(hosts, &1)) |> Enum.map_join(", ", &label/1)} are not observed. Turn some off with `observe: %{\"name\" => false}`",
          nil
        )
      end

    %{
      catalog
      | observed: kept |> Enum.with_index() |> Map.new(),
        over_limit: over,
        problems: Enum.reverse(catalog.problems)
    }
  end

  defp observe(observe, declared, catalog) when is_map(observe) do
    names = MapSet.new(declared, &elem(&1, 0))

    Enum.reduce(observe, {%{}, catalog}, fn {name, value}, {acc, catalog} ->
      cond do
        not is_boolean(value) ->
          {acc,
           add_problem(
             catalog,
             "config :goodbase, GoodBase.Features",
             "observe #{inspect(name)} is #{inspect(value)}. Use true or false",
             nil
           )}

        not MapSet.member?(names, name) ->
          {acc,
           add_problem(
             catalog,
             "config :goodbase, GoodBase.Features",
             "observe names #{inspect(name)}, which no unit declares. Fix the name or remove it",
             nil
           )}

        true ->
          {Map.put(acc, name, value), catalog}
      end
    end)
  end

  defp observe(other, _declared, catalog) do
    {%{},
     add_problem(
       catalog,
       "config :goodbase, GoodBase.Features",
       "observe is #{inspect(other, limit: 5)}. Use a map such as %{\"orders.checkout\" => false}",
       nil
     )}
  end

  defp counts(catalog, nil), do: catalog

  defp counts(catalog, provider) do
    if is_atom(provider) and Code.ensure_loaded?(provider) and
         function_exported?(provider, :counts, 2) do
      %{catalog | counts: provider}
    else
      problem =
        problem(
          "config :goodbase, GoodBase.Features",
          "counts #{inspect(provider)} is not a GoodBase.Features.Counts. Implement counts/2 or remove it",
          nil
        )

      %{catalog | problems: catalog.problems ++ [problem]}
    end
  end

  defp label({name, 1}), do: inspect(name)
  defp label(key), do: inspect(key)

  defp add_problem(catalog, source, message, entry),
    do: %{catalog | problems: [problem(source, message, entry) | catalog.problems]}

  defp problem(%{label: source, plugin: plugin}, message, entry),
    do: %{problem(source, message, entry) | plugin: plugin}

  defp problem(source, message, entry),
    do: %{
      source: source,
      message: message,
      entry: if(entry, do: inspect(entry, limit: 20, printable_limit: 200)),
      plugin: nil
    }

  defp report!(%{problems: []} = catalog, _strict?), do: catalog

  defp report!(catalog, true),
    do:
      raise(
        ArgumentError,
        "invalid feature catalog:\n" <> Enum.map_join(catalog.problems, "\n", &line/1)
      )

  defp report!(catalog, false) do
    Enum.each(catalog.problems, &Logger.error("skipped feature catalog entry: " <> line(&1)))
    catalog
  end

  defp line(%{source: source, message: message}), do: "  #{source}: #{message}"
end
