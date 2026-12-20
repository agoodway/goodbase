defmodule GoodBase.AccountProfilesFixtures do
  @moduledoc false
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  alias GoodBase.AccountProfiles.{Command, Definition, Operation, Query, Reconciler, Store}
  alias GoodBase.Accounts.Scope

  def at, do: ~U[2030-06-01 00:00:00.000000Z]

  def actions,
    do: Command.actions() ++ Query.actions() ++ ~w(preview_assignment preview_change apply_change)

  def definitions do
    [
      struct!(Definition,
        key: "exports",
        label: "Exports",
        kind: :limit,
        default: 100_000,
        meter: :consumption,
        period: :month
      ),
      struct!(Definition,
        key: "seats",
        label: "Seats",
        kind: :limit,
        default: 10,
        meter: :resource,
        period: :none,
        provider: __MODULE__
      ),
      struct!(Definition,
        key: "retention",
        label: "Retention",
        kind: :setting,
        type: :integer,
        default: 90
      )
    ]
  end

  def counts(ids) do
    import Ecto.Query

    GoodBase.Repo.all(
      from m in GoodBase.Accounts.AccountUser,
        where: m.account_id in ^ids,
        group_by: m.account_id,
        select: {m.account_id, count(m.id)}
    )
    |> Map.new()
  end

  def count(account_id),
    do:
      GoodBase.Repo.aggregate(
        Ecto.assoc(%GoodBase.Accounts.Account{id: account_id}, :account_users),
        :count,
        :id
      )

  def operations do
    for surface <- [:api, :mcp], name <- ["show_invoice", "pay_invoice"] do
      %Operation{surface: surface, id: name, group: "invoices", write: name == "pay_invoice"}
    end
  end

  def config do
    [
      default: "standard",
      profiles: [
        %{
          key: "standard",
          label: "Standard",
          ownership: :managed,
          values: %{"exports" => 100_000}
        },
        %{
          key: "partner",
          label: "Partner",
          ownership: :customizable,
          values: %{"mcp" => "read_only"}
        }
      ]
    ]
  end

  def install! do
    for key <- [:extra_profile_sources, :extra_profile_operations] do
      prior = Application.fetch_env(:goodbase, key)

      ExUnit.Callbacks.on_exit(fn -> restore(key, prior) end)

      Application.put_env(
        :goodbase,
        key,
        Keyword.put(Application.get_env(:goodbase, key, []), :invoices, __MODULE__)
      )
    end

    operator = user_scope_fixture(superadmin_fixture())
    account = account_fixture()
    member = member(account, :member)
    admin = member(account, :admin)
    {:ok, _} = Reconciler.apply(0, config())

    {:ok, custom} =
      Store.change(%Command{
        action: "create",
        key: "custom",
        label: "Custom"
      })

    %{
      operator: operator,
      account: account,
      other: account_fixture(),
      member: member,
      admin: admin,
      impersonated:
        Scope.impersonate(operator, member.user, %{
          user: operator.user,
          kind: :installation,
          account_user: nil,
          impersonation_id: Ecto.UUID.generate(),
          expires_at: DateTime.add(DateTime.utc_now(), 600)
        }),
      custom: custom
    }
  end

  defp restore(key, :error), do: Application.delete_env(:goodbase, key)
  defp restore(key, {:ok, value}), do: Application.put_env(:goodbase, key, value)

  defp member(account, role) do
    user = user_fixture()
    account_user_fixture(user, account, role)
    account_scope_fixture(user, account)
  end
end
