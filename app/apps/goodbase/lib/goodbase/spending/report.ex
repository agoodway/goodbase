defmodule GoodBase.Spending.Report do
  @moduledoc "Receipt-based financial reporting and separate current-assignment usage windows."
  import Ecto.Query
  alias GoodBase.AccountProfiles.{Assignment, Catalog, Config, Profile}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Repo
  alias GoodBase.Spending.{Access, Categories}
  alias GoodBase.Usage.Window

  @states ~w(reserved sending confirmed estimated uncertain unbilled cancelled)
  @base """
  WITH receipts AS (
    SELECT c.id,c.state,c.revision,c.period,c.category,c.profile_id,c.units,c.evidence,
      c.inserted_at,e.account_id,e.operation,c.quote->>'provider' AS provider,
      c.quote->>'sku' AS sku,c.quote->'financial' IS NULL AS legacy
    FROM spending_calls c JOIN spending_executions e ON e.id=c.execution_id
    WHERE c.period BETWEEN $1 AND $2
      AND ($3::uuid IS NULL OR e.account_id=$3)
      AND ($4::uuid IS NULL OR c.profile_id=$4)
      AND ($5::text IS NULL OR c.category=$5)
      AND ($6::text IS NULL OR c.state=$6)
  )
  """

  @doc "Totals count each attempt once, independent of the number of allocated buckets."
  def summary(scope, target, opts) do
    read(scope, target, &fetch_summary(target, opts, &1))
  end

  defp fetch_summary(target, opts, admin) do
    with {:ok, args} <- params(target, opts) do
      sql =
        @base <>
          """
          , grouped AS (
            SELECT account_id::text,profile_id::text,category,operation,provider,sku,state,legacy,
              count(*) AS attempts,sum(coalesce((units->>'money')::numeric,0)) AS money,
              min(period) AS first_day,max(period) AS last_day
            FROM receipts GROUP BY account_id,profile_id,category,operation,provider,sku,state,legacy
          )
          SELECT statement_timestamp() AS as_of, grouped.* FROM (SELECT 1) anchor LEFT JOIN grouped ON true
          ORDER BY account_id,profile_id,category,operation,provider,sku,state,legacy
          """

      [first | _] = rows = query(sql, args)
      groups = Enum.reject(rows, &is_nil(&1.state))

      result = %{
        as_of: first.as_of,
        totals: totals(groups),
        by_category: group(groups, [:category]),
        by_operation: group(groups, [:category, :operation, :provider, :sku]),
        coverage: coverage(groups, opts)
      }

      if admin, do: {:ok, Map.put(result, :groups, groups)}, else: {:ok, result}
    end
  end

  @doc "Computes headroom for a single account and calendar month against a resolved limit."
  def balance("unlimited", _), do: %{remaining: "unlimited", overage: 0}

  def balance(limit, used) when is_integer(limit) and is_integer(used),
    do: %{remaining: max(limit - used, 0), overage: max(used - limit, 0)}

  defp coverage(groups, opts) do
    unknown = Enum.filter(groups, &(&1.legacy and is_nil(&1.profile_id)))

    %{
      providers: provider_dates(groups, opts),
      unknown_count: Enum.sum_by(unknown, & &1.attempts),
      unknown: totals(unknown),
      unassigned: totals(Enum.filter(groups, &(!&1.legacy and is_nil(&1.profile_id)))),
      first_receipt: Enum.min_by(groups, & &1.first_day, Date, fn -> %{} end)[:first_day],
      last_receipt: Enum.max_by(groups, & &1.last_day, Date, fn -> %{} end)[:last_day],
      gaps:
        [:unmetered_providers_excluded] ++
          if(unknown == [], do: [], else: [:unknown_historical_profile])
    }
  end

  defp provider_dates(groups, %{from: first, to: last}) do
    dates = Application.get_env(:goodbase, GoodBase.Spending, [])[:provider_coverage] || %{}

    (Map.keys(dates) ++ Enum.map(groups, & &1.provider))
    |> Enum.filter(&Access.label?/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn provider ->
      start =
        case dates[provider] do
          %Date{} = date -> date
          _ -> nil
        end

      gap =
        cond do
          is_nil(start) or Date.after?(start, last) -> {first, last}
          Date.after?(start, first) -> {first, Date.add(start, -1)}
          true -> nil
        end

      %{provider: provider, start: start, gap: gap}
    end)
  end

  defp group(groups, keys) do
    groups
    |> Enum.group_by(&Map.take(&1, keys))
    |> Enum.sort()
    |> Enum.map(fn {key, rows} -> Map.merge(key, totals(rows)) end)
  end

  defp amount(groups, states),
    do: Enum.sum_by(groups, fn g -> if g.state in states, do: g.money, else: 0 end)

  defp totals(groups) do
    counts =
      Enum.reduce(groups, %{}, fn g, acc ->
        Map.update(acc, g.state, g.attempts, &(&1 + g.attempts))
      end)

    amount = &amount(groups, &1)

    %{
      confirmed: amount.(["confirmed"]),
      estimated: amount.(["estimated"]),
      held: amount.(~w(reserved sending)),
      uncertain: amount.(["uncertain"]),
      unbilled: amount.(["unbilled"]),
      cancelled: amount.(["cancelled"]),
      exposure: amount.(~w(confirmed estimated reserved sending uncertain)),
      counts: counts,
      calls: counts |> Map.drop(~w(reserved cancelled)) |> Map.values() |> Enum.sum(),
      reserved_count: Map.get(counts, "reserved", 0),
      cancelled_count: Map.get(counts, "cancelled", 0),
      unbilled_count: Map.get(counts, "unbilled", 0)
    }
  end

  @doc "Returns a stable page including revision evidence only for administrators."
  def calls(scope, target, opts) do
    read(scope, target, &fetch_calls(target, opts, &1))
  end

  defp fetch_calls(target, opts, admin) do
    with {:ok, args} <- params(target, opts),
         page when is_integer(page) and page in 1..2_147_483_647 <- Map.get(opts, :page, 1),
         size when is_integer(size) and size in 1..100 <- Map.get(opts, :page_size, 25) do
      sql =
        @base <>
          """
          , page AS (SELECT * FROM receipts ORDER BY period DESC,inserted_at DESC,id DESC LIMIT $7 OFFSET $8)
          SELECT statement_timestamp() AS as_of, totals.total,p.id::text,p.state,p.revision,p.period,p.category,
            p.operation,p.provider,p.sku,p.profile_id::text,p.account_id::text,p.units,p.evidence,p.legacy,
            j.details->'before' AS prior_units,j.details->'after' AS revised_units
          FROM (SELECT count(*) AS total FROM receipts) totals LEFT JOIN page p ON true
          LEFT JOIN LATERAL (
            SELECT details FROM spending_journal
            WHERE $9::boolean AND subject=p.id::text AND revision <= p.revision
              AND event <> 'backfill_allocation'
            ORDER BY revision DESC LIMIT 1
          ) j ON true
          ORDER BY p.period DESC,p.inserted_at DESC,p.id DESC
          """

      [first | _] = rows = query(sql, args ++ [size, (page - 1) * size, admin])
      items = for row <- rows, row.id, do: project(row, admin)

      {:ok,
       %{
         as_of: first.as_of,
         items: items,
         total: first.total,
         next_page: if(first.total > page * size, do: page + 1)
       }}
    else
      _ -> {:error, :invalid}
    end
  end

  defp project(row, true), do: Map.drop(row, [:as_of, :total])

  defp project(row, false),
    do: Map.take(row, [:id, :state, :period, :category, :operation, :units])

  defp params(target, %{from: %Date{} = first, to: %Date{} = last} = opts) do
    category = opts[:category]
    state = opts[:state]

    if Date.diff(last, first) in 0..30 and (is_nil(category) or Categories.valid_slug?(category)) and
         (is_nil(state) or state in @states) do
      {:ok, [first, last, id(target, :account), id(target, :profile), category, state]}
    else
      {:error, :invalid}
    end
  end

  defp params(_, _), do: {:error, :invalid}
  defp id({kind, value}, kind), do: Ecto.UUID.dump!(value)
  defp id(_, _), do: nil

  @columns ~w(as_of account_id profile_id category operation provider sku state legacy attempts money first_day last_day total id revision period units evidence prior_units revised_units)a
  @keys Map.new(@columns, &{Atom.to_string(&1), &1})

  defp query(sql, args) do
    %{columns: columns, rows: rows} = Repo.query!(sql, args)
    keys = Enum.map(columns, &Map.fetch!(@keys, &1))

    Enum.map(rows, fn row ->
      Map.new(Enum.zip(keys, row), fn
        {key, %Decimal{} = amount} -> {key, Decimal.to_integer(amount)}
        pair -> pair
      end)
    end)
  end

  @doc "Groups current Usage by current effective profile, meter and period."
  def usage_windows(scope, target, %DateTime{} = at) do
    read(scope, target, &fetch_usage_windows(target, at, &1))
  end

  def usage_windows(_, _, _), do: {:error, :invalid}

  defp fetch_usage_windows(target, at, admin) do
    meters =
      for d <- Catalog.definitions(),
          d.kind == :limit,
          into: %{},
          do: {d.key, Window.bounds(d, at)}

    filter =
      Enum.reduce(meters, dynamic(false), fn {key, {start, _}}, acc ->
        dynamic([w], ^acc or (w.key == ^key and w.period == ^start))
      end)

    query =
      from w in Window,
        join: config in Config,
        on: config.id == 1,
        left_join: x in Assignment,
        on: x.account_id == w.account_id,
        left_join: p in Profile,
        on:
          p.id == x.profile_id or
            (is_nil(x.account_id) and p.key == fragment("?->>'default'", config.snapshot)),
        where: ^filter,
        group_by: [p.id, w.key, w.period],
        order_by: [p.id, w.key, w.period],
        select: %{
          profile_id: p.id,
          key: w.key,
          period: w.period,
          current: sum(w.current),
          reserved: sum(w.reserved)
        }

    items =
      for row <- Repo.all(scoped(query, target)) do
        {_, reset} = Map.fetch!(meters, row.key)

        item =
          Map.merge(row, %{
            current: Decimal.to_integer(row.current),
            reserved: Decimal.to_integer(row.reserved),
            reset_at: reset
          })

        if admin, do: item, else: Map.delete(item, :profile_id)
      end

    {:ok, %{as_of: at, items: items}}
  end

  defp scoped(query, :installation), do: query
  defp scoped(query, {:account, id}), do: where(query, [w], w.account_id == ^id)
  defp scoped(query, {:profile, id}), do: where(query, [..., p], p.id == ^id)

  defp read(scope, target, fun) do
    cond do
      not valid_target?(target) ->
        {:error, :invalid}

      match?(%Scope{account: %{id: _}}, scope) and target == {:account, scope.account.id} ->
        Access.member(scope, "spending:view", fn _ -> fun.(false) end)

      Scope.superadmin?(scope) ->
        Access.admin(scope, fn -> fun.(true) end)

      true ->
        {:error, :forbidden}
    end
  end

  defp valid_target?(:installation), do: true

  defp valid_target?({type, id}) when type in [:account, :profile] and is_binary(id),
    do: Ecto.UUID.cast(id) == {:ok, id}

  defp valid_target?(_), do: false
end
