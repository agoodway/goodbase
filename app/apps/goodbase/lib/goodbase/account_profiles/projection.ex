defmodule GoodBase.AccountProfiles.Projection do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.AccountProfiles.{Catalog, Override, Preview, Store}
  alias GoodBase.Accounts.{AccountUser, Scope, ServiceAccount}
  alias GoodBase.{FeatureFlags, Repo, Usage}
  alias GoodBase.Usage.Window

  @doc "Check current membership or operator access before reading account data."
  def read(scope, q, at) do
    with {:ok, id} <- account(scope, q.account_id) do
      project(q.action, id, q, at)
    end
  end

  defp account(%Scope{account: %{id: id}} = scope, target) when is_nil(target) or id == target do
    if allowed?(scope, id), do: {:ok, id}, else: {:error, :unauthorized}
  end

  defp account(scope, id) when is_binary(id) do
    with :ok <- FeatureFlags.authorize_superadmin(scope) do
      if Repo.get(GoodBase.Accounts.Account, id), do: {:ok, id}, else: {:error, :not_found}
    end
  end

  defp account(_, _), do: {:error, :unauthorized}

  defp allowed?(scope, id) do
    case Scope.principal(scope) do
      {:membership, m} ->
        member?(m, id, scope.user.id)

      {:service_account, s, g} ->
        Repo.exists?(
          from a in ServiceAccount,
            where:
              a.id == ^s and a.account_id == ^id and a.generation == ^g and a.status == :active
        )

      {:admin_api_key, _} ->
        FeatureFlags.authorize_superadmin(scope) == :ok

      _ ->
        false
    end
  end

  defp member?(m, id, user_id) do
    Repo.exists?(
      from a in AccountUser,
        where:
          a.id == ^m and a.account_id == ^id and a.user_id == ^user_id and
            is_nil(a.locked_at)
    )
  end

  defp project("list_visible_expirations", id, q, at) do
    rows =
      from o in Override,
        where:
          not like(o.key, "spending.monthly.%") and o.account_id == ^id and not o.internal and
            o.expires_at > ^at,
        order_by: [o.expires_at, o.key],
        select: %{key: o.key, expires_at: o.expires_at}

    paged(filter_key(rows, q.key), q)
  end

  defp project("read_usage_history", id, q, _) do
    rows =
      from w in Window,
        where: w.account_id == ^id,
        order_by: [desc: w.period, asc: w.key],
        select: map(w, [:key, :period, :current, :reserved])

    paged(filter_key(rows, q.key), q)
  end

  defp project(action, id, q, at) do
    layers = Store.layers(id, at)

    defs =
      Enum.filter(Catalog.definitions(), fn d ->
        d.key != "alerts" and d.type != :usd_nanos and (is_nil(q.key) or d.key == q.key) and
          (action != "read_usage" or d.kind == :limit)
      end)

    page(defs, q, fn d ->
      case action do
        "read_usage" ->
          usage_row(id, d, at)

        "read_effective_profile" ->
          %{key: d.key, label: d.label, value: Preview.decision(d, layers).value}
      end
    end)
  end

  defp usage_row(id, d, at) do
    case Usage.status(id, d.key, at) do
      {:ok, status} ->
        Map.merge(status, %{key: d.key, label: d.label})

      {:error, :invalid_meter} ->
        %{
          key: d.key,
          label: d.label,
          current: nil,
          reserved: nil,
          remaining: nil,
          limit: nil,
          reset: nil
        }
    end
  end

  defp filter_key(rows, nil), do: rows
  defp filter_key(rows, key), do: where(rows, [row], row.key == ^key)

  @doc "Project one page from a list of definitions."
  def page(items, q, fun \\ &Function.identity/1) do
    {:ok,
     %{
       total: length(items),
       items: items |> Enum.slice((q.page - 1) * q.page_size, q.page_size) |> Enum.map(fun)
     }}
  end

  @doc "Count and project one page of a database query."
  def paged(query, q, fun \\ &Function.identity/1) do
    rows = Repo.all(from r in query, limit: ^q.page_size, offset: ^((q.page - 1) * q.page_size))
    {:ok, %{total: Repo.aggregate(query, :count), items: Enum.map(rows, fun)}}
  end
end
