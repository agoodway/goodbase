defmodule GoodBase.AccountProfiles.Queries do
  @moduledoc "Read models for operators and separately authorized account projections."
  import Ecto.Query

  alias GoodBase.AccountProfiles.{
    Assignment,
    Catalog,
    Config,
    History,
    Operation,
    Override,
    Preview,
    Profile,
    Projection,
    Query,
    Store
  }

  alias GoodBase.Accounts.Account
  alias GoodBase.{FeatureFlags, Repo}

  @doc "Check the caller and return a page of items with its total count."
  def query(scope, %Query{} = q) do
    at = DateTime.utc_now()

    if q.action in Query.account_actions() do
      Projection.read(scope, q, at)
    else
      with :ok <- FeatureFlags.authorize_superadmin(scope), do: inspect_query(q.action, q, at)
    end
  end

  defp inspect_query(action, q, _) when action in ["list", "inspect"] do
    rows = from p in Profile, order_by: p.key
    rows = if q.profile_id, do: where(rows, [p], p.id == ^q.profile_id), else: rows

    rows =
      if q.search, do: where(rows, [p], ilike(p.label, ^("%" <> q.search <> "%"))), else: rows

    Projection.paged(rows, q, &History.plain/1)
  end

  defp inspect_query("list_assignments", q, _) do
    default = Config.current().snapshot["default"]

    rows =
      from a in Account,
        left_join: x in Assignment,
        on: x.account_id == a.id,
        left_join: p in Profile,
        on: p.id == x.profile_id or (is_nil(x.account_id) and p.key == ^(default || "")),
        order_by: a.id,
        select: %{
          account_id: a.id,
          name: a.name,
          profile_id: p.id,
          key: p.key,
          implicit: is_nil(x.account_id)
        }

    rows = if q.account_id, do: where(rows, [a], a.id == ^q.account_id), else: rows
    rows = if q.profile_id, do: where(rows, [_, _, p], p.id == ^q.profile_id), else: rows
    Projection.paged(rows, q)
  end

  defp inspect_query("list_overrides", q, _) do
    rows = from o in Override, order_by: [o.key, o.id]
    rows = if q.account_id, do: where(rows, [o], o.account_id == ^q.account_id), else: rows
    rows = if q.profile_id, do: where(rows, [o], o.profile_id == ^q.profile_id), else: rows
    rows = if q.key, do: where(rows, [o], o.key == ^q.key), else: rows
    Projection.paged(rows, q, fn o -> %{History.plain(o) | value: o.value["value"]} end)
  end

  defp inspect_query("inspect_history", q, _), do: Projection.paged(History.entries(), q)

  defp inspect_query("list_operations", q, at) do
    reviews =
      Repo.all(from r in "account_profile_reviews", select: {r.key, r.fingerprint}) |> Map.new()

    layers = layers(q, at)

    rows =
      for d <- Catalog.definitions(),
          op = d.operation,
          op != nil,
          is_nil(q.search) or
            String.contains?(String.downcase(d.key <> " " <> op.group), String.downcase(q.search)),
          reviewed <- [reviews[d.key] == Operation.fingerprint(op)],
          not q.unreviewed or not reviewed do
        op
        |> Map.from_struct()
        |> Map.merge(%{key: d.key, reviewed: reviewed})
        |> Map.merge(Preview.decision(d, layers))
      end

    Projection.page(rows, q)
  end

  defp inspect_query(action, q, at) when action in ["inspect_sources", "read_alert_policy"] do
    layers = layers(q, at)
    key = if action == "read_alert_policy", do: "alerts", else: q.key
    defs = Enum.filter(Catalog.definitions(), &(is_nil(key) or &1.key == key))

    Projection.page(defs, q, fn d ->
      Map.merge(Preview.decision(d, layers), %{key: d.key, label: d.label})
    end)
  end

  defp inspect_query(_, _, _), do: {:error, :invalid_action}

  defp layers(%{account_id: id}, at) when is_binary(id), do: Store.layers(id, at)

  defp layers(q, _) do
    snapshot = Config.current().snapshot
    global = Repo.all(from o in Override, where: is_nil(o.profile_id) and is_nil(o.account_id))

    base = %{
      global: values(global),
      installation: snapshot["values"] || %{},
      locks: snapshot["locks"] || %{}
    }

    if q.profile_id do
      profile = Repo.get(Profile, q.profile_id)
      rows = Repo.all(from o in Override, where: o.profile_id == ^q.profile_id)

      Map.merge(base, %{
        profile_file: (profile && profile.values) || %{},
        profile_admin: if(profile && profile.ownership != "managed", do: values(rows), else: %{})
      })
    else
      base
    end
  end

  defp values(rows), do: Map.new(rows, &{&1.key, &1.value["value"]})
end
