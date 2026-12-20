defmodule GoodBase.Hooks.RuleEngine.Adapter do
  @moduledoc "Static rule templates and the Phase 1 selection port."
  @behaviour GoodBase.Hooks.Rules
  @behaviour GoodBase.Hooks.Callback
  @behaviour GoodBase.Hooks.Observer
  alias GoodBase.Authorization.Catalog
  alias GoodBase.Hooks.{Handler, Rule, RuleEngine, Schema}
  alias GoodBase.Hooks.RuleEngine.{Compiler, Delivery, Lineage, Mapper, Store}
  alias GoodBase.Repo

  @doc "Validates trusted choices and indexes them by hook key and action ID."
  def build!(choices) do
    index = Map.new(choices, fn %{handler: h} = c -> {{h.key, h.id}, c} end)
    if map_size(index) != length(choices), do: raise(ArgumentError, "duplicate rule action")
    actions(index)
    index
  end

  @impl true
  def actions(index) do
    Map.new(index, fn {key, %{handler: %Handler{} = h} = c} ->
      true = key == {h.key, h.id}
      validate!(c)
      {key, %{h | callback: __MODULE__}}
    end)
  end

  defp validate!(c) do
    h = c.handler
    true = map_size(c.inputs) <= 16 and map_size(c.fields) <= 128

    validate_schema!(c)
    for {_, s} <- c.fields, do: true = Schema.id?(s.source)

    for {_, s} <- c.inputs do
      true = Map.get(s, :from, []) -- Map.keys(c.fields) == []
    end

    for p <- c.configure, do: Catalog.fetch!(p)
    if h.kind in [:action, :emit], do: Catalog.fetch!(c.permission)
    if h.kind == :check, do: true = c.inputs == %{}

    callbacks!(h, c)
  end

  defp validate_schema!(c) do
    for {id, s} <- Map.to_list(c.inputs) ++ Map.to_list(c.fields) do
      true =
        Schema.id?(id) and
          id not in ~w(scope account_id user_id principal grant binding execution lineage delivery_id effect_key permissions generation)

      true = s.type in [:string, :integer, :boolean, :uuid, :enum]
      validate_options!(s)

      if s.type == :enum,
        do: true = length(s.values) in 1..100 and Enum.all?(s.values, &is_binary/1)

      if Map.has_key?(s, :default), do: true = Mapper.scalar?(s.default, s)
    end
  end

  defp validate_options!(s) do
    for k <- [:nullable, :required, :predicate, :mapping, :preview, :literal, :durable],
        do: true = is_boolean(Map.get(s, k, false))

    min = Map.get(s, :min, if(s.type == :string, do: 0, else: -9_223_372_036_854_775_808))
    max = Map.get(s, :max, if(s.type == :string, do: 1024, else: 9_223_372_036_854_775_807))
    true = is_integer(min) and is_integer(max) and min <= max
    if s.type == :string, do: true = min >= 0 and max <= 1024
    Compiler.bounded!(Map.get(s, :values, []))
    Compiler.bounded!(Map.get(s, :default))
  end

  defp callbacks!(h, c) do
    if h.kind != :check do
      true = Code.ensure_loaded?(c.module) and function_exported?(c.module, :execute, 3)
    end

    if h.kind == :emit do
      true = c.effect == :local_receipt and is_atom(c.resolver) and not is_nil(c.resolver)
      true = function_exported?(c.module, :grant, 2)
    end
  end

  @impl true
  def select(ctx, d, data, index) do
    if d.kind in [:emit, :action] and not Repo.managed_transaction?() do
      {:error, :transaction_required}
    else
      snapshot(fn -> candidates(ctx, d, data, index) end)
    end
  end

  defp candidates(ctx, d, data, index) do
    with :ok <- GoodBase.Plugins.Store.access(ctx.account_id) do
      rows = Store.rows(ctx.account_id, d.key, true)

      if length(rows) > 32,
        do: {:error, :limit},
        else: collect(rows, ctx, data, {index, Store.snapshot(ctx.account_id, d.key, index)})
    end
  end

  defp snapshot(fun) do
    if Repo.in_transaction?(), do: fun.(), else: Repo.transact(fun)
  end

  defp collect(rows, ctx, data, index) do
    Enum.reduce_while(rows, {:ok, []}, fn r, {:ok, acc} ->
      case select_row(r, ctx, data, index) do
        {:ok, pin} ->
          {:cont, {:ok, [pin | acc]}}

        {:error, reason} when reason in [:inactive, :stale_binding, :no_match] ->
          {:cont, {:ok, acc}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp select_row(r, ctx, data, {index, snapshot}) do
    with {:ok, p, bindings} <- Store.load(r, index, snapshot),
         :ok <- Store.check_code(p.choice) do
      h = p.choice.handler

      pin = %Rule{
        id: r.id,
        revision: r.revision,
        priority: r.priority,
        account_id: r.account_id,
        action_id: h.id,
        provider: h.action_provider,
        version: h.action_version,
        bindings: bindings,
        capabilities: h.capabilities
      }

      if h.kind == :emit, do: freeze(p, ctx, data, pin), else: {:ok, pin}
    end
  end

  defp freeze(p, ctx, data, pin) do
    with {:ok, inputs} <- evaluate(p, data, pin),
         {:ok, lineage} <- Lineage.push(pin.id),
         {:ok, grant} <- Delivery.grant(ctx, p.choice, inputs),
         do: {:ok, %{pin | inputs: inputs, grant: grant, lineage: lineage}}
  end

  @impl true
  def current?(pin, index) do
    case Store.get(pin.account_id, pin.id) do
      %{enabled: true, revision: rev} = r when rev == pin.revision ->
        case Compiler.compile(r.definition, index) do
          {:ok, %{choice: %{handler: h}}} ->
            same?(pin, r, h)

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp same?(pin, r, h) do
    {h.id, h.key, h.version, h.action_provider, h.action_version, h.capabilities} ==
      {pin.action_id, r.hook_key, r.hook_version, pin.provider, pin.version, pin.capabilities} and
      r.priority == pin.priority and r.priority == r.definition["priority"] and
      r.kind == Compiler.result(h.kind) and
      Enum.map(pin.bindings, & &1.generation) ==
        Enum.map(h.capabilities, fn {_, {:plugin, id}, _} -> r.bindings[id] end) and
      r.bindings == Store.generations(pin.bindings)
  end

  @impl true
  def call(inv, data), do: call(inv, data, RuleEngine.index())

  @doc "Rechecks a selected rule and evaluates it against the current input and supplied index."
  def call(inv, data, index) do
    pin = inv.rule

    with %{enabled: true, revision: rev, hook_key: key} = r
         when rev == pin.revision and key == inv.key <- Store.get(pin.account_id, pin.id),
         {:ok, p, _} <- Store.load(r, index),
         true <- same?(pin, r, p.choice.handler),
         {:ok, inputs} <- evaluate(p, data, pin),
         {:ok, lineage} <- Lineage.push(pin.id) do
      Lineage.within(lineage, fn -> execute(p.choice, inv, inputs, data) end)
    else
      {:error, :no_match} -> skip(inv.kind)
      {:error, _} = error -> error
      _ -> {:error, :stale_binding}
    end
  rescue
    _ -> {:error, :rule_failed}
  end

  defp execute(%{handler: %{kind: :check, id: id}}, _, _, _), do: {:error, id}

  defp execute(%{handler: %{kind: :action}} = c, inv, inputs, _) do
    Delivery.protected(inv.context.scope, c, inputs, fn ->
      c.module.execute(inv.context.scope, inputs, %{rule_id: inv.rule.id})
    end)
  end

  defp execute(c, inv, inputs, data), do: c.module.execute(inv.context.scope, inputs, data)
  defp skip(:filter), do: {:ok, %{}}
  defp skip(:contribute), do: {:ok, []}
  defp skip(_), do: :ok

  defp evaluate(p, data, pin) do
    start = System.monotonic_time()
    result = Compiler.evaluate(p, Mapper.project(data, p.choice.fields))

    outcome =
      case result do
        {:ok, %{matched: true}} -> :matched
        {:ok, _} -> :no_match
        _ -> :invalid
      end

    :telemetry.execute(
      [:goodbase, :hook_rule, :evaluate, :stop],
      %{duration: System.monotonic_time() - start},
      %{
        account_id: pin.account_id,
        rule_id: pin.id,
        revision: pin.revision,
        choice: pin.action_id,
        version: pin.version,
        hook: p.choice.handler.key,
        outcome: outcome
      }
    )

    case result do
      {:ok, %{matched: true, inputs: inputs}} -> {:ok, inputs}
      _ -> {:error, outcome}
    end
  end

  @impl true
  def handle(event, target), do: handle(event, target, RuleEngine.index())
  defdelegate handle(event, target, index), to: Delivery
end
