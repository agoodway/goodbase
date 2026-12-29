defmodule GoodBase.AdminJSON do
  @moduledoc """
  The maps that the admin MCP tools and `/api/v1/admin` return for
  installation-wide records, so both show the same fields.
  """

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{AccountUser, User}
  alias GoodBase.Authorization.Role

  @doc "A row of `GoodBase.Accounts.search_users/2`."
  @spec user_row(%{user: User.t(), account_count: non_neg_integer()}) :: map()
  def user_row(%{user: %User{} = user, account_count: count}) do
    user |> user_summary() |> Map.put(:account_count, count)
  end

  @doc "A user with their account memberships and roles."
  @spec user_detail(User.t()) :: map()
  def user_detail(%User{} = user) do
    memberships = Accounts.list_user_memberships(user)

    user
    |> user_summary()
    |> Map.merge(%{
      account_count: length(memberships),
      memberships: Enum.map(memberships, &membership/1)
    })
  end

  defp user_summary(%User{} = user) do
    %{
      id: user.id,
      email: user.email,
      superadmin: user.superadmin,
      confirmed: not is_nil(user.confirmed_at),
      confirmed_at: utc(user.confirmed_at),
      inserted_at: utc(user.inserted_at),
      updated_at: utc(user.updated_at)
    }
  end

  defp membership(%AccountUser{} = membership) do
    %{
      account_id: membership.account.id,
      account_name: membership.account.name,
      account_slug: membership.account.slug,
      account_status: membership.account.status,
      joined_at: utc(membership.inserted_at),
      roles: Enum.map(membership.roles, &role/1)
    }
  end

  defp role(%Role{} = role) do
    %{id: role.id, name: role.name, template_key: role.template_key}
  end

  # Columns without a time zone hold UTC. Say so, as clients expect an offset.
  defp utc(%NaiveDateTime{} = time), do: DateTime.from_naive!(time, "Etc/UTC")
  defp utc(time), do: time
end
