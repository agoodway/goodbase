defmodule GoodBase.MCP.AdminTools.FeatureFlags do
  @moduledoc """
  Optional superadmin MCP tools for inspecting and managing feature flags
  (`GoodBase.FeatureFlags`).

  Include this module in an admin MCP server's `components:`:

      defmodule MyApp.MCP.AdminServer do
        use GoodBase.MCP.Server,
          admin: true,
          name: "my-app-admin",
          version: "1.0.0",
          components: [GoodBase.MCP.AdminTools.FeatureFlags]
      end

  `list_feature_flags`, `get_feature_flag`, `list_feature_flag_groups`, and
  `evaluate_feature_flag` require `mcp:read`. `create_feature_flag`,
  `update_feature_flag`, `set_feature_flag_enabled`, `set_feature_flag_rollout`,
  `set_feature_flag_account_override`, `add_feature_flag_account`,
  `remove_feature_flag_account`, `set_feature_flag_user_override`,
  `remove_feature_flag_user_override`, `set_feature_flag_group_override`, and
  `remove_feature_flag_group_override` require `mcp:write`. Every write passes
  the caller's superadmin scope to `GoodBase.FeatureFlags` so superadmin status
  is re-verified against Postgres and mutations are recorded in `GoodBase.Audit`.
  Destructive flag deletion (`delete_flag/2`) is intentionally omitted; turn a
  flag off and clear its targeting rules instead, or delete it from
  `/admin/feature-flags`.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.Authorization
  alias GoodBase.FeatureFlags
  alias GoodBase.FeatureFlags.{Catalog, Definition, Flag, GroupCatalog, Rollout}
  alias GoodBase.MCP.{Context, Result}

  access "list_feature_flags", scope: :read, superadmin: true

  tool "list_feature_flags",
       "List installation feature flags with lifecycle status, global state, rollout, and override counts" do
    param(:include_unconfigured, :boolean,
      default: true,
      description: "Include catalog-declared flags not yet created in Postgres (default true)"
    )

    annotations(readOnlyHint: true)

    run(fn args, state ->
      with_superadmin(state, fn _scope ->
        include_unconfigured? = Map.get(args, :include_unconfigured, true)

        flags =
          FeatureFlags.list_catalog_entries()
          |> maybe_filter_unconfigured(include_unconfigured?)
          |> Enum.map(&catalog_entry_summary/1)

        Result.ok(%{flags: flags})
      end)
    end)
  end

  access "get_feature_flag", scope: :read, superadmin: true

  tool "get_feature_flag",
       "Fetch one feature flag by id or name, including its rollout and account, user, and group overrides" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")
    annotations(readOnlyHint: true)

    run(fn args, state ->
      with_superadmin(state, fn _scope ->
        case resolve_flag(args) do
          {:ok, flag} -> Result.ok(%{flag: flag_detail(flag)})
          error -> format_error(error)
        end
      end)
    end)
  end

  access "list_feature_flag_groups", scope: :read, superadmin: true

  tool "list_feature_flag_groups",
       "List all registered feature flag targeting groups with their keys, labels, and descriptions" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      with_superadmin(state, fn _scope ->
        groups =
          Enum.map(GroupCatalog.list(), fn group ->
            %{
              key: group.key,
              label: group.label,
              description: group.description
            }
          end)

        Result.ok(%{groups: groups})
      end)
    end)
  end

  access "evaluate_feature_flag", scope: :read, superadmin: true

  tool "evaluate_feature_flag",
       "Evaluate a feature flag (globally, for an account slug, for a user email, or both) and return its effective state, reason, and rollout score" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:account_slug, :string,
      description: "Optional account slug to evaluate the flag for (e.g. \"acme-corp\")"
    )

    param(:user_email, :string,
      description: "Optional user email to evaluate the flag for (e.g. \"alice@example.com\")"
    )

    annotations(readOnlyHint: true)

    run(fn args, state ->
      with_superadmin(state, fn _scope ->
        with {:ok, flag_name} <- resolve_flag_name(args),
             {:ok, account} <- resolve_optional_account(args[:account_slug]),
             {:ok, user} <- resolve_optional_user(args[:user_email]) do
          target = build_eval_scope(account, user)
          %{enabled?: enabled?, reason: reason} = evaluate_name(flag_name, target)

          Result.ok(%{
            flag_name: flag_name,
            enabled: enabled?,
            reason: format_reason(reason),
            score: extract_score(reason),
            account_slug: account && account.slug,
            user_email: user && user.email
          })
        else
          error -> format_error(error)
        end
      end)
    end)
  end

  access "create_feature_flag", scope: :write, superadmin: true

  tool "create_feature_flag",
       "Create a new feature flag (off by default unless enabled is true)" do
    param(:name, :string,
      required: true,
      description:
        "Flag name checked in code: lowercase letters, digits, and underscores, starting with a letter (max 60 chars)"
    )

    param(:description, :string,
      description:
        "Optional description of what the flag controls (max 500 chars; defaults to catalog description)"
    )

    param(:enabled, :boolean,
      default: false,
      description: "Whether the flag starts enabled for all accounts (default false)"
    )

    run(fn args, state ->
      with_superadmin(state, fn scope ->
        attrs = %{
          name: args.name,
          description: resolve_create_description(args.name, args[:description]),
          enabled: args.enabled
        }

        case FeatureFlags.create_flag(scope, attrs) do
          {:ok, flag} -> Result.ok(%{flag: flag_detail(flag)})
          error -> format_error(error)
        end
      end)
    end)
  end

  access "update_feature_flag", scope: :write, superadmin: true

  tool "update_feature_flag",
       "Update a feature flag's description by id or name" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:description, :string,
      required: true,
      description: "Updated description of what the flag controls (max 500 chars)"
    )

    annotations(idempotentHint: true)

    run(fn %{description: description} = args, state ->
      with_superadmin(state, fn scope ->
        with {:ok, flag} <- resolve_flag(args),
             {:ok, updated} <-
               FeatureFlags.update_flag(scope, flag, %{description: description}) do
          Result.ok(%{flag: flag_detail(updated)})
        else
          error -> format_error(error)
        end
      end)
    end)
  end

  access "set_feature_flag_enabled", scope: :write, superadmin: true

  tool "set_feature_flag_enabled",
       "Switch a feature flag on or off globally by id or name while preserving its targeting overrides and rollout" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:enabled, :boolean,
      required: true,
      description: "true to enable globally for every account, false to disable globally"
    )

    annotations(idempotentHint: true)

    run(fn %{enabled: enabled} = args, state ->
      with_superadmin(state, fn scope ->
        with {:ok, flag} <- resolve_flag(args),
             {:ok, updated} <- FeatureFlags.set_enabled(scope, flag, enabled) do
          Result.ok(%{flag: flag_detail(updated)})
        else
          error -> format_error(error)
        end
      end)
    end)
  end

  access "set_feature_flag_rollout", scope: :write, superadmin: true

  tool "set_feature_flag_rollout",
       "Configure or clear a feature flag's percentage rollout (\"none\", \"accounts\", \"users\", or \"time\")" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:rollout_type, :string,
      required: true,
      enum: ["none", "accounts", "users", "time"],
      description:
        "Rollout type: \"none\" to clear rollout, or \"accounts\", \"users\", or \"time\""
    )

    param(:percentage, :number,
      description:
        "Rollout percentage from 0.01 to 99.99 (required when rollout_type is not \"none\"; ignored when \"none\")"
    )

    annotations(idempotentHint: true)

    run(fn %{rollout_type: raw_type} = args, state ->
      with_superadmin(state, fn scope ->
        with {:ok, flag} <- resolve_flag(args),
             {:ok, rollout_type} <- parse_rollout_type(raw_type),
             {:ok, basis_points} <- parse_rollout_percentage(rollout_type, args[:percentage]),
             {:ok, updated} <- FeatureFlags.set_rollout(scope, flag, rollout_type, basis_points) do
          Result.ok(%{flag: flag_detail(updated)})
        else
          error -> format_error(error)
        end
      end)
    end)
  end

  access "set_feature_flag_account_override", scope: :write, superadmin: true

  tool "set_feature_flag_account_override",
       "Force a feature flag on or off for a specific account by slug, taking precedence over its global state" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:account_slug, :string,
      required: true,
      description: "Account slug (e.g. \"acme-corp\")"
    )

    param(:enabled, :boolean,
      required: true,
      description: "true to force the flag on for this account, false to force it off"
    )

    annotations(idempotentHint: true)

    run(fn %{account_slug: raw_slug, enabled: enabled} = args, state ->
      with_superadmin(state, fn scope ->
        set_account_override(scope, args, raw_slug, enabled)
      end)
    end)
  end

  access "add_feature_flag_account", scope: :write, superadmin: true

  tool "add_feature_flag_account",
       "Enable a feature flag for a specific account by slug, regardless of its global state" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:account_slug, :string,
      required: true,
      description: "Account slug (e.g. \"acme-corp\")"
    )

    annotations(idempotentHint: true)

    run(fn %{account_slug: raw_slug} = args, state ->
      with_superadmin(state, fn scope ->
        set_account_override(scope, args, raw_slug, true)
      end)
    end)
  end

  access "remove_feature_flag_account", scope: :write, superadmin: true

  tool "remove_feature_flag_account",
       "Remove an account from a feature flag's per-account override list by slug" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:account_slug, :string,
      required: true,
      description: "Account slug (e.g. \"acme-corp\")"
    )

    annotations(idempotentHint: true)

    run(fn %{account_slug: raw_slug} = args, state ->
      with_superadmin(state, fn scope ->
        slug = String.trim(raw_slug)

        with {:ok, flag} <- resolve_flag(args),
             {:ok, account} <- fetch_account(slug),
             :ok <- FeatureFlags.remove_account(scope, flag, account.id) do
          Result.ok(%{flag: flag_detail(flag)})
        else
          error -> format_error(error)
        end
      end)
    end)
  end

  access "set_feature_flag_user_override", scope: :write, superadmin: true

  tool "set_feature_flag_user_override",
       "Force a feature flag on or off for a specific user by email, taking highest precedence over account, group, and global rules" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:user_email, :string,
      required: true,
      description: "User email address (e.g. \"alice@example.com\")"
    )

    param(:enabled, :boolean,
      required: true,
      description: "true to force the flag on for this user, false to force it off"
    )

    annotations(idempotentHint: true)

    run(fn %{user_email: raw_email, enabled: enabled} = args, state ->
      with_superadmin(state, fn scope ->
        email = String.trim(raw_email)

        with {:ok, flag} <- resolve_flag(args),
             {:ok, user} <- fetch_user(email),
             {:ok, _user} <- FeatureFlags.set_user_override(scope, flag, user, enabled) do
          Result.ok(%{flag: flag_detail(flag)})
        else
          error -> format_error(error)
        end
      end)
    end)
  end

  access "remove_feature_flag_user_override", scope: :write, superadmin: true

  tool "remove_feature_flag_user_override",
       "Remove a user from a feature flag's per-user override list by email" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:user_email, :string,
      required: true,
      description: "User email address (e.g. \"alice@example.com\")"
    )

    annotations(idempotentHint: true)

    run(fn %{user_email: raw_email} = args, state ->
      with_superadmin(state, fn scope ->
        email = String.trim(raw_email)

        with {:ok, flag} <- resolve_flag(args),
             {:ok, user} <- fetch_user(email),
             :ok <- FeatureFlags.remove_user_override(scope, flag, user.id) do
          Result.ok(%{flag: flag_detail(flag)})
        else
          error -> format_error(error)
        end
      end)
    end)
  end

  access "set_feature_flag_group_override", scope: :write, superadmin: true

  tool "set_feature_flag_group_override",
       "Force a feature flag on or off for a registered targeting group (see list_feature_flag_groups)" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:group_key, :string,
      required: true,
      description: "Registered group key (see list_feature_flag_groups)"
    )

    param(:enabled, :boolean,
      required: true,
      description: "true to force the flag on for this group, false to force it off"
    )

    annotations(idempotentHint: true)

    run(fn %{group_key: raw_key, enabled: enabled} = args, state ->
      with_superadmin(state, fn scope ->
        key = String.trim(raw_key)

        with {:ok, flag} <- resolve_flag(args),
             {:ok, _link} <- FeatureFlags.set_group_override(scope, flag, key, enabled) do
          Result.ok(%{flag: flag_detail(flag)})
        else
          error -> format_error(error)
        end
      end)
    end)
  end

  access "remove_feature_flag_group_override", scope: :write, superadmin: true

  tool "remove_feature_flag_group_override",
       "Remove a group rule from a feature flag by group key (works for both registered and orphaned keys)" do
    param(:id, :string, description: "Feature flag UUID (provide id or name)")
    param(:name, :string, description: "Feature flag name (provide id or name)")

    param(:group_key, :string,
      required: true,
      description: "Group key to remove"
    )

    annotations(idempotentHint: true)

    run(fn %{group_key: raw_key} = args, state ->
      with_superadmin(state, fn scope ->
        key = String.trim(raw_key)
        safe_key = if String.contains?(key, <<0>>), do: "", else: key

        with {:ok, flag} <- resolve_flag(args),
             :ok <- FeatureFlags.remove_group_override(scope, flag, safe_key) do
          Result.ok(%{flag: flag_detail(flag)})
        else
          error -> format_error(error)
        end
      end)
    end)
  end

  defp with_superadmin(state, fun) do
    scope = Context.current().scope

    if Scope.superadmin?(scope) do
      {:ok, fun.(scope), state}
    else
      {:ok, Result.error("Superadmin access is required"), state}
    end
  end

  defp set_account_override(scope, args, raw_slug, enabled) do
    slug = String.trim(raw_slug)

    with {:ok, flag} <- resolve_flag(args),
         {:ok, account} <- fetch_account(slug),
         {:ok, _account} <- FeatureFlags.set_account_override(scope, flag, account, enabled) do
      Result.ok(%{flag: flag_detail(flag)})
    else
      error -> format_error(error)
    end
  end

  defp resolve_flag(args) do
    FeatureFlags.get_flag_by_ref(%{
      id: present_string(args[:id]),
      name: present_string(args[:name])
    })
  end

  defp resolve_flag_name(args) do
    case {present_string(args[:id]), present_string(args[:name])} do
      {nil, nil} ->
        {:error, :missing_identifier}

      {id, _name} when is_binary(id) ->
        with {:ok, %Flag{name: name}} <- FeatureFlags.get_flag(id), do: {:ok, name}

      {nil, name} when is_binary(name) ->
        {:ok, name}
    end
  end

  defp resolve_optional_account(nil), do: {:ok, nil}

  defp resolve_optional_account(raw_slug) when is_binary(raw_slug) do
    case present_string(raw_slug) do
      nil -> {:ok, nil}
      slug -> fetch_account(slug)
    end
  end

  defp resolve_optional_user(nil), do: {:ok, nil}

  defp resolve_optional_user(raw_email) when is_binary(raw_email) do
    case present_string(raw_email) do
      nil -> {:ok, nil}
      email -> fetch_user(email)
    end
  end

  defp build_eval_scope(nil, nil), do: nil
  defp build_eval_scope(%Account{} = account, nil), do: %Scope{account: account}
  defp build_eval_scope(nil, %User{} = user), do: Scope.for_user(user)

  defp build_eval_scope(%Account{} = account, %User{} = user) do
    case Authorization.load_scope(Scope.for_user(user), account) do
      {:ok, %Scope{} = scope} -> scope
      {:error, :unauthorized} -> %Scope{user: user, account: account}
    end
  end

  defp evaluate_name(flag_name, target) do
    if String.contains?(flag_name, <<0>>) do
      %{enabled?: false, reason: :missing}
    else
      FeatureFlags.evaluate(flag_name, target)
    end
  end

  defp parse_rollout_type("none"), do: {:ok, :none}
  defp parse_rollout_type("accounts"), do: {:ok, :accounts}
  defp parse_rollout_type("users"), do: {:ok, :users}
  defp parse_rollout_type("time"), do: {:ok, :time}
  defp parse_rollout_type(_other), do: {:error, :invalid_rollout_type}

  defp parse_rollout_percentage(:none, _percentage), do: {:ok, nil}

  defp parse_rollout_percentage(_type, nil),
    do: {:error, {:invalid_percentage, "is required when rollout_type is not \"none\""}}

  defp parse_rollout_percentage(_type, percentage) do
    case Rollout.parse_percentage(percentage) do
      {:ok, basis_points} -> {:ok, basis_points}
      {:error, message} -> {:error, {:invalid_percentage, message}}
    end
  end

  defp present_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present_string(_other), do: nil

  defp fetch_account(slug) do
    if slug == "" or String.contains?(slug, <<0>>) do
      {:error, {:account_not_found, slug}}
    else
      case Accounts.get_account_by_slug(slug) do
        %Account{} = account -> {:ok, account}
        nil -> {:error, {:account_not_found, slug}}
      end
    end
  end

  defp fetch_user(email) do
    if email == "" or String.contains?(email, <<0>>) do
      {:error, {:user_not_found, email}}
    else
      case Accounts.get_user_by_email(email) do
        %User{} = user -> {:ok, user}
        nil -> {:error, {:user_not_found, email}}
      end
    end
  end

  defp maybe_filter_unconfigured(entries, true), do: entries

  defp maybe_filter_unconfigured(entries, false) do
    Enum.reject(entries, &is_nil(&1.flag))
  end

  defp resolve_create_description(name, raw_description) do
    case present_string(raw_description) do
      nil -> catalog_description(name) || raw_description
      _present -> raw_description
    end
  end

  defp catalog_description(name) when is_binary(name) do
    case Catalog.fetch(String.trim(name)) do
      {:ok, %Definition{description: description}} when is_binary(description) -> description
      _other -> nil
    end
  end

  defp catalog_description(_name), do: nil

  defp catalog_entry_summary(%{flag: %Flag{} = flag} = entry) do
    flag
    |> flag_summary()
    |> Map.merge(lifecycle_fields(entry))
  end

  defp catalog_entry_summary(%{flag: nil, name: name, definition: definition} = entry) do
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

  defp flag_detail(%Flag{} = flag) do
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

  defp format_error({:error, :missing_identifier}),
    do: Result.error("Provide either id or name")

  defp format_error({:error, :not_found}),
    do: Result.error("Feature flag not found")

  defp format_error({:error, :unauthorized}),
    do: Result.error("Superadmin access is required")

  defp format_error({:error, {:account_not_found, ""}}),
    do: Result.error("Account not found")

  defp format_error({:error, {:account_not_found, missing}}),
    do: Result.error("Account not found: #{missing}")

  defp format_error({:error, {:user_not_found, ""}}),
    do: Result.error("User not found")

  defp format_error({:error, {:user_not_found, missing}}),
    do: Result.error("User not found: #{missing}")

  defp format_error({:error, :invalid_rollout_type}),
    do: Result.error("rollout_type must be one of: none, accounts, users, time")

  defp format_error({:error, {:invalid_percentage, message}}),
    do: Result.error("percentage #{message}")

  defp format_error({:error, %Ecto.Changeset{} = changeset}),
    do: Result.error(format_changeset(changeset))

  defp format_changeset(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, errors} -> "#{field} #{Enum.join(errors, ", ")}" end)
  end
end
