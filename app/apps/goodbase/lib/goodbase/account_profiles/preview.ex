defmodule GoodBase.AccountProfiles.Preview do
  @moduledoc false
  import Ecto.Query

  alias GoodBase.Spending.Categories

  alias GoodBase.AccountProfiles.{
    Assignment,
    Catalog,
    Changes,
    History,
    Override,
    Profile,
    Resolver,
    Store
  }

  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Usage.{Receipt, Window}

  @doc "Capture current layers and revisions before staging a proposal."
  def capture(cmd, config, at) do
    ids = targets(cmd, config)
    defs = Catalog.definitions()
    overrides = Repo.all(from o in Override, order_by: o.id)
    previous = overrides |> Enum.filter(&matches?(&1, cmd)) |> Enum.map(&History.plain/1)
    rows = Store.preview_layers(ids, at)

    revision =
      {config, Repo.aggregate(History.entries(), :count),
       Repo.all(from p in Profile, order_by: p.id), overrides, defs,
       Enum.map(rows, fn {id, layers} -> {id, layers.revision} end)}

    %{previous: previous, revision: revision, rows: rows, defs: defs}
  end

  defp matches?(o, cmd) do
    cond do
      cmd.action in ~w(assign clear_assignment bulk_assign) -> o.account_id in Changes.ids(cmd)
      cmd.profile_id -> o.profile_id == cmd.profile_id
      true -> is_nil(o.profile_id) and o.account_id == cmd.account_id and o.key == cmd.key
    end
  end

  defp targets(cmd, config) do
    cond do
      cmd.action in ~w(create duplicate mark_reviewed) ->
        []

      cmd.action in ~w(assign clear_assignment bulk_assign) ->
        Changes.ids(cmd)

      cmd.account_id ->
        [cmd.account_id]

      cmd.profile_id ->
        profile_targets(cmd, config)

      true ->
        Repo.all(from a in Account, order_by: a.id, select: a.id)
    end
  end

  defp profile_targets(cmd, config) do
    default = Repo.get_by(Profile, key: config.snapshot["default"] || "")
    implicit = default != nil and default.id == cmd.profile_id

    Repo.all(
      from a in Account,
        left_join: x in Assignment,
        on: x.account_id == a.id,
        where: x.profile_id == ^cmd.profile_id or (^implicit and is_nil(x.account_id)),
        select: a.id,
        order_by: a.id
    )
  end

  @doc "Compare the staged state and return a page bound to the full evaluation."
  def compare(scope, cmd, state, at) do
    diffs =
      state.rows
      |> Stream.chunk_every(500)
      |> Stream.flat_map(fn batch ->
        ids = Enum.map(batch, &elem(&1, 0))
        proposals = Map.new(Store.preview_layers(ids, at))

        fallbacks =
          if cmd.expires_at, do: Map.new(Store.preview_layers(ids, cmd.expires_at)), else: %{}

        usage = balances(ids, at, state.defs)

        for {id, before} <- batch,
            proposed = Map.fetch!(proposals, id),
            d <- state.defs,
            previous = decision(d, before),
            current = decision(d, proposed),
            previous != current or d.key == cmd.key or Map.has_key?(proposed.permanent, d.key) or
              Map.has_key?(proposed.temporary, d.key) do
          %{
            account_id: id,
            key: d.key,
            before: previous,
            after: current,
            fallback: fallbacks[id] && decision(d, fallbacks[id]),
            warnings: warnings(d, id, proposed, current, usage)
          }
        end
      end)

    initial = {scope.user.id, scope.admin_api_key, %{cmd | page: 1}, state.revision}

    digest =
      :crypto.hash_update(
        :crypto.hash_init(:sha256),
        :erlang.term_to_binary(initial, [:deterministic])
      )

    start = (cmd.page - 1) * 50

    {total, page, warnings, digest} =
      Enum.reduce(diffs, {0, [], [], digest}, fn diff, {index, page, warnings, digest} ->
        page = if index in start..(start + 49), do: [diff | page], else: page
        digest = :crypto.hash_update(digest, :erlang.term_to_binary(diff, [:deterministic]))
        {index + 1, page, Enum.uniq(warnings ++ diff.warnings), digest}
      end)

    %{
      affected_count: length(state.rows),
      total: total,
      diffs: Enum.reverse(page),
      warnings: warnings,
      token: Base.url_encode64(:crypto.hash_final(digest), padding: false)
    }
  end

  @doc "Select the public operator fields of the winning policy."
  def decision(d, layers) do
    case Resolver.decide(d, layers) do
      {:ok, decision} ->
        Map.take(decision, [:value, :source, :source_key, :locked])

      {:error, {:invalid_value, key}} ->
        %{value: nil, source: :invalid, source_key: key, locked: Map.has_key?(layers.locks, key)}
    end
  end

  defp warnings(d, id, layers, current, usage) do
    redundant = redundant?(d, layers, current)

    over =
      (d.kind == :limit or d.type == :usd_nanos) and is_integer(current.value) and
        balance(id, d, usage) > current.value

    for {warning, true} <- [
          redundant_override: redundant,
          over_limit: over,
          locked: current.locked
        ],
        do: warning
  end

  defp redundant?(d, layers, %{source: source} = current)
       when source in [:temporary, :permanent] do
    below = Map.update!(layers, source, &Map.delete(&1, current.source_key))
    current.value == decision(d, below).value
  end

  defp redundant?(_, _, _), do: false

  defp balances(ids, at, defs) do
    periods = Enum.map([:none, :day, :month], &elem(Window.bounds(&1, at), 0))

    totals =
      Repo.all(
        from w in Window,
          left_join: r in Receipt,
          on: r.window_id == w.id and r.state == "pending" and r.expires_at > ^at,
          where: w.account_id in ^ids and w.period in ^periods,
          group_by: w.id,
          select:
            {{w.account_id, w.key, w.period},
             w.current + type(coalesce(sum(r.units), 0), :integer)}
      )

    keys =
      for id <- ids,
          suffix <- ["total" | Enum.map(Categories.all(), &"category/#{&1}")],
          do: monthly_key(id, suffix, at)

    money =
      Repo.all(from b in "spending_buckets", where: b.key in ^keys, select: {b.key, b.exposure})

    providers = for %{kind: :limit, meter: :resource, provider: provider} <- defs, do: provider
    resources = Map.new(Enum.uniq(providers), &{&1, &1.counts(ids)})
    {at, Map.new(totals ++ money), resources}
  end

  defp monthly_key(id, suffix, at) do
    GoodBase.Spending.Window.bucket("monthly", DateTime.to_date(at), "financial/#{id}/#{suffix}")
  end

  defp balance(id, %{type: :usd_nanos, key: "spending.monthly." <> suffix}, {at, totals, _}) do
    key = monthly_key(id, String.replace(suffix, ".", "/"), at)
    get_in(totals, [key, "money"]) || 0
  end

  defp balance(id, %{meter: :resource, provider: provider}, {_, _, resources}),
    do: Map.get(Map.fetch!(resources, provider), id, 0)

  defp balance(id, d, {at, totals, _}) do
    {period, _} = Window.bounds(d, at)
    Map.get(totals, {id, d.key, period}, 0) |> trunc()
  end
end
