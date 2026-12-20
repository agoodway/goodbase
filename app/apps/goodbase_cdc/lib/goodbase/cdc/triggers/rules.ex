defmodule GoodBase.CDC.Triggers.Rules do
  @moduledoc false
  import GoodBase.CDC
  alias GoodBase.Authorization.Catalog
  alias GoodBase.CDC.{Change, Triggers}

  alias GoodBase.CDC.Triggers.ActionJob

  @marker "public.cdc_trigger_markers"
  @limits [
    active: 24,
    active_per_account: 4,
    active_per_rule: 8,
    matches_per_change: 4,
    backlog: 1000,
    starts_per_minute: 100
  ]

  @doc "Returns the deployment-owned trigger configuration."
  def settings, do: Application.get_env(:goodbase_cdc, Triggers, [])

  @doc "Merges explicit limits with finite defaults."
  def limits, do: Keyword.merge(@limits, settings()[:limits] || [])

  @doc "Indexes the declared rules by their stable string names."
  def rules,
    do: for({name, r} <- settings()[:rules] || [], into: %{}, do: {Atom.to_string(name), r})

  @doc "Returns the only internal table allowed in a trigger publication."
  def marker, do: @marker

  @doc "Validates declarations, worker schemas, projections and the write graph."
  def validate!(opts) do
    if Triggers in Keyword.values(opts[:destinations]) do
      [:triggers] = for {id, Triggers} <- opts[:destinations], do: id
      true = settings()[:enabled] == true
      true = Keyword.get(settings(), :mode, :observe) in [:observe, :live]

      [] =
        Keyword.keys(settings()) -- [:enabled, :mode, :rules, :limits, :paused, :action_adapter]

      true =
        Keyword.keyword?(settings()[:rules]) and map_size(rules()) == length(settings()[:rules]) and
          map_size(rules()) in 1..128

      for {key, n} <- limits(), do: true = key in Keyword.keys(@limits) and n in 1..100_000

      [
        account_column: "account_id",
        key: ["id"],
        operations: [insert: [fields: ["id"], routes: [triggers: [fields: ["id"]]]]]
      ] = opts[:tables][@marker]

      Catalog.fetch!("cdc:manage")
      validate_graph!(opts)
    else
      false = Map.has_key?(opts[:tables], @marker)
    end

    :ok
  end

  defp validate_graph!(opts) do
    graph = :digraph.new([:acyclic])

    try do
      for {name, r} <- rules() do
        true = Regex.match?(~r/\A[a-z][a-z0-9_]{0,62}\z/, name)
        validate_rule!(r)

        for op <- r[:operations] do
          route = opts[:tables][r[:table]][:operations][op][:routes][:triggers]
          [] = Enum.uniq(Enum.map(selectors(r), &elem(&1, 1))) -- route[:fields]

          for {image, _} <- selectors(r) do
            true =
              image in [:before, :after] and
                (op == :update or image == if(op == :insert, do: :after, else: :before))
          end
        end

        for dest <- r[:writes] do
          true = Regex.match?(~r/\A[a-z_][a-z0-9_]*\.[a-z_][a-z0-9_]*\z/, dest)
          from = :digraph.add_vertex(graph, r[:table])
          to = :digraph.add_vertex(graph, dest)
          false = match?({:error, _}, :digraph.add_edge(graph, from, to))
        end
      end
    after
      :digraph.delete(graph)
    end
  end

  defp validate_rule!(r) do
    [] =
      Keyword.keys(r) --
        [
          :version,
          :table,
          :operations,
          :target,
          :spending,
          :permission,
          :input,
          :writes,
          :transition,
          :equals,
          :serialize_by,
          :visibility,
          :expose,
          :revision_key
        ]

    true = r[:version] in 1..2_147_483_647 and r[:table] != @marker
    true = is_list(r[:writes]) and is_map(r[:input]) and is_map(Keyword.get(r, :equals, %{}))
    [_ | _] = r[:operations]
    Catalog.fetch!(r[:permission])
    true = Keyword.get(r, :visibility, :private) in [:private, :owner, :account]
    [] = Keyword.get(r, :expose, []) -- [:status, :attempt, :rule]
    if r[:serialize_by], do: true = Map.has_key?(r[:input], r[:serialize_by])
    validate_target!(r)
  end

  @doc "Maps actions to the single PgFlow job without changing the pinned product target."
  def worker(r) do
    case r[:target] do
      {:action, _} -> {:job, ActionJob}
      target -> target
    end
  end

  defp validate_target!(r) do
    {kind, mod} = worker(r)
    {type, target} = r[:target]
    true = Code.ensure_loaded?(target)

    if type == :action do
      nil = r[:revision_key]
      adapter = settings()[:action_adapter]
      true = Code.ensure_loaded?(adapter) and function_exported?(adapter, :run, 3)
      :ok = adapter.validate(target, target.cdc_schema(), r[:writes])

      if Keyword.has_key?(r, :spending) do
        true = GoodBase.Spending.Access.label?(r[:spending])
        true = function_exported?(adapter, :request, 3)
      end
    else
      false = Keyword.has_key?(r, :spending) or mod == ActionJob
      true = function_exported?(mod, :cdc_perform, 4)
    end

    true = kind in [:job, :flow]
    %{flow_type: ^kind, steps: steps, opts: opts} = mod.__pgflow_definition__()
    true = length(steps) in 1..16
    validate_steps!(steps, opts)
    validate_schema!(target, r)
  end

  defp validate_steps!(steps, opts) do
    for s <- steps do
      false = s.if_defined? or s.if_not_defined?
      true = s.start_delay in [nil, 0] and s.when_exhausted in [nil, :fail]

      true =
        s.step_type == :single and (s.max_attempts || opts[:max_attempts]) in 1..3 and
          (s.timeout || opts[:timeout]) in 1..60
    end
  end

  defp validate_schema!(mod, r) do
    true =
      function_exported?(mod, :cdc_authorized?, 2)

    if r[:revision_key] do
      [_, _ | _] = r[:revision_key]
      [] = r[:revision_key] -- Map.keys(r[:input])
      true = function_exported?(mod, :cdc_batch, 3) and :insert in r[:operations]
    end

    schema = mod.cdc_schema()
    true = is_map(schema) and MapSet.new(Map.keys(schema)) == MapSet.new(Map.keys(r[:input]))
    for {k, v} <- schema, do: true = is_binary(k) and v in [:integer, :string, :boolean]
  end

  defp selectors(r) do
    tests = for {k, _} <- r[:equals] || %{}, do: {:after, k}

    transition =
      case r[:transition] do
        nil -> []
        {k, a, b} when a !== b -> [{:before, k}, {:after, k}]
      end

    Map.values(r[:input]) ++ tests ++ transition
  end

  @doc "Checks published column types and pins each version to its first digest."
  def register!(opts, source) do
    if opts[:destinations][:triggers] == Triggers do
      for {name, r} <- rules() do
        validate_types!(source, r)
        hash = fingerprint(r)

        [[^hash]] =
          query(
            """
            INSERT INTO cdc_trigger_versions(rule,version,digest) VALUES ($1,$2,$3)
            ON CONFLICT(rule,version) DO UPDATE SET digest=cdc_trigger_versions.digest RETURNING digest
            """,
            [name, r[:version], hash]
          ).rows
      end
    end
  end

  defp validate_types!(source, r) do
    relation = source["relations"][r[:table]]
    types = Map.new(relation["columns"], fn [k, t | _] -> {k, type(t)} end)

    if :update in r[:operations] and Enum.any?(selectors(r), &(elem(&1, 0) == :before)),
      do: true = relation["full"]

    {_, mod} = r[:target]
    for {key, {_, field}} <- r[:input], do: true = types[field] == mod.cdc_schema()[key]
    for {k, v} <- r[:equals] || %{}, do: true = valid?(types[k], v)

    if r[:transition] do
      {k, a, b} = r[:transition]
      true = valid?(types[k], a) and valid?(types[k], b)
    end
  end

  @doc "Hashes the rule, input schema, PgFlow shape and compiled target."
  def fingerprint(r) do
    {_, mod} = r[:target]
    {_, job} = worker(r)
    base = {r, mod.cdc_schema(), job.__pgflow_definition__(), mod.module_info(:md5)}

    if job == ActionJob do
      adapter = settings()[:action_adapter]
      digest({base, adapter, adapter.module_info(:md5), job.module_info(:md5)})
    else
      digest(base)
    end
  end

  defp type(t) when t in ~w(int2 int4 int8), do: :integer
  defp type("bool"), do: :boolean
  defp type(t) when t in ~w(text varchar uuid numeric date timestamp timestamptz), do: :string
  defp type(_), do: :unsupported
  defp valid?(:unsupported, _), do: false
  defp valid?(_, nil), do: true
  defp valid?(:integer, v), do: is_integer(v)
  defp valid?(:boolean, v), do: is_boolean(v)
  defp valid?(:string, v), do: is_binary(v)

  @doc "Checks all projected keys and their JSON scalar types."
  def input?(mod, input),
    do:
      is_map(input) and map_size(input) == map_size(mod.cdc_schema()) and
        Enum.all?(mod.cdc_schema(), fn {k, t} ->
          Map.has_key?(input, k) and valid?(t, input[k])
        end)

  @doc "Evaluates predicates and projects a bounded input from allowlisted images."
  def project(r, data, old) do
    values =
      Map.new(selectors(r), fn {image, k} = s ->
        row = if image == :before, do: old, else: data
        {s, Change.project(row, [k])[k]}
      end)

    matches = Enum.all?(r[:equals] || %{}, fn {k, v} -> values[{:after, k}] === v end)

    transition =
      case r[:transition] do
        nil -> true
        {k, a, b} -> values[{:before, k}] === a and values[{:after, k}] === b
      end

    if matches and transition, do: project_input(r, values), else: :skip
  rescue
    _ -> :unavailable
  end

  defp project_input(r, values) do
    input = Map.new(r[:input], fn {k, s} -> {k, values[s]} end)
    {_, mod} = r[:target]

    cond do
      not input?(mod, input) or byte_size(Jason.encode!(input)) > 8192 -> :invalid
      r[:serialize_by] != nil and is_nil(input[r[:serialize_by]]) -> :invalid
      Enum.any?(r[:revision_key] || [], &is_nil(input[&1])) -> :invalid
      true -> {:match, input}
    end
  end
end
