defmodule GoodBase.AdminJSON do
  @moduledoc """
  The maps that the admin MCP tools and `/api/v1/admin` return for
  installation-wide records, so both show the same fields.
  """

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{AccountUser, User}
  alias GoodBase.Authorization.Role
  alias GoodBase.Settings
  alias GoodBase.Settings.Setting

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

  @doc "A settings source with its settings, as `GoodBase.Settings.Catalog.grouped/0` pairs them."
  @spec settings_source({module(), [Setting.t()]}) :: map()
  def settings_source({source, settings}) do
    %{key: source.key(), name: source.name(), settings: Enum.map(settings, &setting/1)}
  end

  @doc """
  A setting with its value and where that comes from. The values of a secret
  or `redact: true` setting are `"[REDACTED]"`.
  """
  @spec setting(Setting.t()) :: map()
  def setting(%Setting{} = setting) do
    redacted? = Setting.redacted?(setting)
    visible = &if(redacted?, do: "[REDACTED]", else: &1)

    %{
      key: setting.key,
      label: setting.label,
      group: setting.group,
      description: setting.description,
      type: Atom.to_string(setting.type),
      value: visible.(Settings.value(setting)),
      base_value: visible.(Settings.base_value(setting)),
      default: visible.(setting.default),
      redacted: redacted?,
      origin: Atom.to_string(Settings.origin(setting)),
      locked: Settings.locked?(setting),
      env: setting.env,
      min: setting.min,
      max: setting.max,
      max_length: setting.max_length,
      options: setting.options && Enum.map(Setting.select_options(setting), &elem(&1, 1))
    }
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
