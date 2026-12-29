defmodule GoodBase.AdminJSON do
  @moduledoc """
  The maps that the admin MCP tools and `/api/v1/admin` return for
  installation-wide records, so both show the same fields.
  """

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, AccountUser, User}
  alias GoodBase.Authorization.Role
  alias GoodBase.FeatureFlags
  alias GoodBase.FeatureFlags.{Flag, Group}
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

  @doc "An entry of `GoodBase.FeatureFlags.list_catalog_entries/0`, whose flag may not exist yet."
  @spec flag_entry(FeatureFlags.catalog_entry()) :: map()
  def flag_entry(%{flag: %Flag{} = flag} = entry) do
    flag
    |> flag_summary()
    |> Map.merge(lifecycle_fields(entry))
  end

  def flag_entry(%{flag: nil, name: name, definition: definition} = entry) do
    %{
      id: nil,
      name: name,
      description: definition && definition.description,
      enabled: false,
      rollout: %{type: "none", basis_points: nil, percentage: nil},
      account_count: 0,
      account_allow_count: 0,
      account_deny_count: 0,
      user_count: 0,
      group_count: 0,
      inserted_at: nil,
      updated_at: nil
    }
    |> Map.merge(lifecycle_fields(entry))
  end

  defp lifecycle_fields(%{status: status, definition: definition}) do
    %{
      status: Atom.to_string(status),
      owner: definition && definition.owner,
      sunset_on: format_date(definition && definition.sunset_on),
      source: format_source(definition && definition.source)
    }
  end

  defp format_date(%Date{} = date), do: Date.to_iso8601(date)
  defp format_date(_other), do: nil

  defp format_source(source) when is_binary(source), do: source
  defp format_source(source) when is_atom(source) and not is_nil(source), do: inspect(source)
  defp format_source(_other), do: nil

  defp flag_summary(%Flag{} = flag) do
    %{
      id: flag.id,
      name: flag.name,
      description: flag.description,
      enabled: flag.enabled,
      rollout: rollout_map(flag),
      account_count: flag.account_count,
      account_allow_count: flag.account_allow_count,
      account_deny_count: flag.account_deny_count,
      user_count: flag.user_count,
      group_count: flag.group_count,
      inserted_at: flag.inserted_at,
      updated_at: flag.updated_at
    }
  end

  @doc "A flag with its account, user and group overrides."
  @spec flag(Flag.t()) :: map()
  def flag(%Flag{} = flag) do
    account_overrides = FeatureFlags.list_flag_account_overrides(flag)
    user_overrides = FeatureFlags.list_flag_user_overrides(flag)
    group_overrides = FeatureFlags.list_flag_group_overrides(flag)
    allow_count = Enum.count(account_overrides, & &1.enabled)
    deny_count = length(account_overrides) - allow_count

    flag
    |> flag_summary()
    |> Map.merge(%{
      account_count: length(account_overrides),
      account_allow_count: allow_count,
      account_deny_count: deny_count,
      user_count: length(user_overrides),
      group_count: length(group_overrides),
      accounts: Enum.map(account_overrides, &account_override_map/1),
      users: Enum.map(user_overrides, &user_override_map/1),
      groups: Enum.map(group_overrides, &group_override_map/1)
    })
  end

  defp rollout_map(%Flag{rollout_type: type, rollout_basis_points: bp}) do
    %{
      type: Atom.to_string(type || :none),
      basis_points: bp,
      percentage: bp && bp / 100
    }
  end

  defp account_override_map(%{account: %Account{} = account, enabled: enabled}) do
    %{
      id: account.id,
      name: account.name,
      slug: account.slug,
      status: account.status,
      enabled: enabled
    }
  end

  defp user_override_map(%{user: %User{} = user, enabled: enabled}) do
    %{
      id: user.id,
      email: user.email,
      enabled: enabled
    }
  end

  defp group_override_map(%{group_key: key, group: group, enabled: enabled}) do
    %{
      key: key,
      label: group && group.label,
      enabled: enabled,
      registered: not is_nil(group)
    }
  end

  @doc "A group that a flag can target."
  @spec flag_group(Group.t()) :: map()
  def flag_group(%Group{} = group),
    do: %{key: group.key, label: group.label, description: group.description}

  @doc "Whether the flag named `name` is on for `account` and `user`, and why."
  @spec flag_evaluation(String.t(), Account.t() | nil, User.t() | nil) :: map()
  def flag_evaluation(name, account, user) do
    %{enabled?: enabled?, reason: reason} = FeatureFlags.evaluate_for(name, account, user)

    %{
      flag_name: name,
      enabled: enabled?,
      reason: format_reason(reason),
      score: extract_score(reason),
      account_slug: account && account.slug,
      user_email: user && user.email
    }
  end

  defp format_reason(:global), do: "global"
  defp format_reason(:default), do: "default"
  defp format_reason(:missing), do: "missing"
  defp format_reason({:user_override, enabled}), do: "user_override:#{enabled}"
  defp format_reason({:account_override, enabled}), do: "account_override:#{enabled}"
  defp format_reason({:group, key, enabled}), do: "group:#{key}:#{enabled}"
  defp format_reason({:rollout, type, bp, _opts}), do: "rollout:#{type}:#{bp}"
  defp format_reason({:rollout_excluded, type, bp, _opts}), do: "rollout_excluded:#{type}:#{bp}"
  defp format_reason({:rollout, type, bp}), do: "rollout:#{type}:#{bp}"
  defp format_reason({:rollout_excluded, type, bp}), do: "rollout_excluded:#{type}:#{bp}"

  defp extract_score({:rollout, _type, _bp, score: score}), do: score
  defp extract_score({:rollout_excluded, _type, _bp, score: score}), do: score
  defp extract_score(_reason), do: nil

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
