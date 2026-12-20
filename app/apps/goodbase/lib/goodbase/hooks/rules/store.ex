defmodule GoodBase.Hooks.RuleEngine.Store do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.Hooks
  alias GoodBase.Hooks.RuleEngine.{Compiler, Rule}
  alias GoodBase.Hooks.Schema
  alias GoodBase.Plugins.Activation
  alias GoodBase.Plugins.Store, as: PluginStore
  alias GoodBase.Repo

  @doc "Includes rules whose hook is no longer registered."
  def account_rows(account) do
    Repo.all(
      from r in Rule, where: r.account_id == ^account, order_by: [r.hook_key, r.priority, r.id]
    )
  end

  @doc "Returns rules for one account and hook ordered by priority and ID."
  def rows(account, key, enabled \\ false) do
    q =
      from r in Rule,
        where: r.account_id == ^account and r.hook_key == ^key,
        order_by: [r.priority, r.id]

    Repo.all(if enabled, do: where(q, [r], r.enabled), else: q)
  end

  @doc "Finds an account rule with an optional row lock inside the current transaction."
  def get(account, id, lock \\ nil) do
    if Schema.uuid?(id) do
      q = from r in Rule, where: r.account_id == ^account and r.id == ^id

      case lock do
        :write -> Repo.one(lock(q, "FOR UPDATE"))
        :share -> Repo.one(lock(q, "FOR SHARE"))
        nil -> Repo.one(q)
      end
    end
  end

  @doc "Returns a rule only if its account and expected revision match."
  def fetch(account, id, rev, lock) do
    case get(account, id, lock) do
      nil -> {:error, :not_found}
      %{revision: ^rev} = r -> {:ok, r}
      _ -> {:error, :stale_revision}
    end
  end

  @doc "Checks whether enabled override rules reserve any of the requested hook keys."
  def conflict?(account, keys),
    do:
      Repo.exists?(
        from r in Rule,
          where:
            r.account_id == ^account and r.enabled and r.kind == "override" and
              r.hook_key in ^keys
      )

  @doc "Batches the binding checks for enabled rules, including missing providers."
  def account_snapshot(account, rows, index) do
    enabled = Enum.filter(rows, & &1.enabled)
    keys = MapSet.new(enabled, & &1.hook_key)

    caps =
      for {{key, _}, c} <- index,
          MapSet.member?(keys, key),
          cap <- c.handler.capabilities,
          do: cap

    active =
      if Enum.any?(enabled, &(map_size(&1.bindings) > 0)),
        do: Enum.map(PluginStore.rows(account), & &1.plugin_id),
        else: []

    %{selection: select_caps(account, Enum.uniq(caps)), active: active}
  end

  @doc "Selects plugin bindings once for all choices on the hook."
  def snapshot(account, key, index) do
    capabilities = for {{^key, _}, c} <- index, cap <- c.handler.capabilities, do: cap
    select_caps(account, Enum.uniq(capabilities))
  end

  defp select_caps(_, []), do: {:ok, %{}}

  defp select_caps(account, caps) do
    candidates = for {key, owner, id} <- caps, do: %{key: key, owner: owner, id: id}

    with {:ok, selected} <- Activation.select(account, candidates, nil),
         do: {:ok, Map.new(selected)}
  end

  defp pins(_, %{capabilities: []}, _), do: {:ok, []}
  defp pins(account, h, %{selection: {:error, _}}), do: pins(account, h, nil)
  defp pins(account, h, %{selection: selection}), do: pins(account, h, selection)
  defp pins(account, h, nil), do: pins(account, h, select_caps(account, h.capabilities))

  defp pins(_, h, {:ok, selected}) do
    bindings = Enum.map(h.capabilities, &Map.get(selected, &1))
    if nil in bindings, do: {:error, :inactive}, else: {:ok, bindings}
  end

  defp pins(_, _, error), do: error

  @doc "Indexes pinned generations by plugin ID for persistence."
  def generations(bindings), do: Map.new(bindings, &{&1.plugin_id, &1.generation})

  @doc "Recompiles the stored document and verifies its routing metadata and binding generations."
  def load(r, index, snapshot \\ nil) do
    with {:ok, plan} <- Compiler.compile(r.definition, index),
         true <- matches?(r, plan),
         {:ok, bindings} <- pins(r.account_id, plan.choice.handler, snapshot),
         true <- generations(bindings) == r.bindings || {:error, :stale_binding} do
      {:ok, plan, bindings}
    else
      {:error, {:invalid, _}} -> missing(r, snapshot)
      false -> {:error, :incompatible}
      error -> error
    end
  end

  defp missing(r, %{active: active}), do: missing_status(r, active)

  defp missing(r, _),
    do: missing_status(r, Enum.map(PluginStore.rows(r.account_id), & &1.plugin_id))

  defp missing_status(r, active) do
    if Map.keys(r.bindings) -- active == [],
      do: {:error, :incompatible},
      else: {:error, :inactive}
  end

  defp matches?(r, %{choice: %{handler: h}, document: d}),
    do:
      r.hook_key == h.key and r.hook_version == h.version and r.priority == d["priority"] and
        r.kind == Compiler.result(h.kind)

  @doc "Prepares a proposed rule and checks active reservations before persistence."
  def candidate(r, plan, enabled, keys) do
    h = plan.choice.handler

    updated = %{
      r
      | hook_key: h.key,
        hook_version: h.version,
        priority: plan.document["priority"],
        kind: Compiler.result(h.kind),
        definition: plan.document,
        enabled: enabled
    }

    if enabled do
      with {:ok, pins} <- pins(r.account_id, h, nil),
           new = %{updated | bindings: generations(pins)},
           :ok <- compatible(r, new),
           :ok <- available(new, plan.choice, keys),
           do: {:ok, new}
    else
      {:ok, %{updated | bindings: %{}}}
    end
  end

  defp compatible(%{enabled: false}, _), do: :ok

  defp compatible(old, new) do
    cond do
      old.hook_key != new.hook_key or old.kind != new.kind -> {:error, :conflict}
      old.bindings != new.bindings -> {:error, :stale_binding}
      true -> :ok
    end
  end

  defp available(r, c, keys) do
    others = rows(r.account_id, r.hook_key, true) |> Enum.reject(&(&1.id == r.id))
    handlers = Map.get(Hooks.runtime().catalog.handlers, r.hook_key, [])

    cond do
      length(others) >= 32 ->
        {:error, :limit}

      r.kind == "override" and
          (r.hook_key in keys or others != [] or Enum.any?(handlers, &(&1.owner == :host))) ->
        {:error, :conflict}

      collision?(r, c, others, handlers) ->
        {:error, :conflict}

      true ->
        :ok
    end
  end

  @doc "Rejects actions that would duplicate an installed handler’s effect."
  def check_code(%{handler: h} = c) do
    handlers = Map.get(Hooks.runtime().catalog.handlers, h.key, [])

    if collision?(%{kind: Compiler.result(h.kind)}, c, [], handlers),
      do: {:error, :conflict},
      else: :ok
  end

  defp collision?(r, c, others, handlers) do
    r.kind == "action" and c[:independent] != true and
      (Enum.any?(others, &(&1.definition["then"]["key"] == c.handler.id)) or
         Enum.any?(handlers, &(&1.id == c.handler.id)))
  end

  @doc "Inserts or updates a prepared rule within the caller’s locked transaction."
  def save(%{id: nil} = r) do
    if Repo.aggregate(from(x in Rule, where: x.account_id == ^r.account_id), :count) >= 256,
      do: {:error, :limit},
      else: Repo.insert(r)
  end

  def save(r) do
    old = get(r.account_id, r.id, :write)

    Ecto.Changeset.change(
      old,
      Map.take(r, [
        :hook_key,
        :hook_version,
        :kind,
        :priority,
        :definition,
        :enabled,
        :bindings,
        :revision
      ])
    )
    |> Ecto.Changeset.unique_constraint([:account_id, :hook_key])
    |> Repo.update()
  end
end
