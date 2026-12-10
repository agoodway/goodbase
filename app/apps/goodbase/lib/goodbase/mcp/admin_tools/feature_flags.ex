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

  `list_feature_flags` and `get_feature_flag` require `mcp:read`.
  `create_feature_flag`, `set_feature_flag_enabled`,
  `add_feature_flag_account`, and `remove_feature_flag_account` require
  `mcp:write`. Destructive flag deletion (`delete_flag/1`) is intentionally
  omitted; turn a flag off and clear its account list instead, or delete it
  from `/admin/feature-flags`.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.FeatureFlags
  alias GoodBase.FeatureFlags.Flag
  alias GoodBase.MCP.{Context, Result}

  access "list_feature_flags", scope: :read, superadmin: true

  tool "list_feature_flags",
       "List all installation feature flags with their global state and per-account override counts" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      with_superadmin(state, fn ->
        flags = FeatureFlags.list_flags()
        Result.ok(%{flags: Enum.map(flags, &flag_summary/1)})
      end)
    end)
  end

  access "get_feature_flag", scope: :read, superadmin: true

  tool "get_feature_flag",
       "Fetch one feature flag by id, including the accounts it is enabled for" do
    param(:id, :string, required: true, description: "Feature flag UUID")
    annotations(readOnlyHint: true)

    run(fn %{id: id}, state ->
      with_superadmin(state, fn ->
        case FeatureFlags.get_flag(id) do
          {:ok, flag} -> Result.ok(%{flag: flag_detail(flag)})
          {:error, :not_found} -> Result.error("Feature flag not found")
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
      description: "Optional description of what the flag controls (max 500 chars)"
    )

    param(:enabled, :boolean,
      default: false,
      description: "Whether the flag starts enabled for all accounts (default false)"
    )

    run(fn args, state ->
      with_superadmin(state, fn ->
        attrs = %{
          name: args.name,
          description: args[:description],
          enabled: args.enabled
        }

        case FeatureFlags.create_flag(attrs) do
          {:ok, flag} -> Result.ok(%{flag: flag_detail(flag)})
          {:error, %Ecto.Changeset{} = changeset} -> Result.error(format_changeset(changeset))
        end
      end)
    end)
  end

  access "set_feature_flag_enabled", scope: :write, superadmin: true

  tool "set_feature_flag_enabled",
       "Switch a feature flag on or off globally while preserving its per-account list" do
    param(:id, :string, required: true, description: "Feature flag UUID")

    param(:enabled, :boolean,
      required: true,
      description: "true to enable globally for every account, false to disable globally"
    )

    annotations(idempotentHint: true)

    run(fn %{id: id, enabled: enabled}, state ->
      with_superadmin(state, fn ->
        with {:ok, flag} <- FeatureFlags.get_flag(id),
             {:ok, updated} <- FeatureFlags.set_enabled(flag, enabled) do
          Result.ok(%{flag: flag_detail(updated)})
        else
          {:error, :not_found} -> Result.error("Feature flag not found")
          {:error, %Ecto.Changeset{} = changeset} -> Result.error(format_changeset(changeset))
        end
      end)
    end)
  end

  access "add_feature_flag_account", scope: :write, superadmin: true

  tool "add_feature_flag_account",
       "Enable a feature flag for a specific account by slug, regardless of its global state" do
    param(:id, :string, required: true, description: "Feature flag UUID")

    param(:account_slug, :string,
      required: true,
      description: "Account slug (e.g. \"acme-corp\")"
    )

    annotations(idempotentHint: true)

    run(fn %{id: id, account_slug: raw_slug}, state ->
      with_superadmin(state, fn ->
        slug = String.trim(raw_slug)

        with {:ok, flag} <- FeatureFlags.get_flag(id),
             {:ok, account} <- fetch_account(slug),
             {:ok, _account} <- FeatureFlags.add_account(flag, account) do
          Result.ok(%{flag: flag_detail(flag)})
        else
          {:error, :not_found} -> Result.error("Feature flag not found")
          {:error, {:account_not_found, missing}} -> Result.error("Account not found: #{missing}")
          {:error, %Ecto.Changeset{} = changeset} -> Result.error(format_changeset(changeset))
        end
      end)
    end)
  end

  access "remove_feature_flag_account", scope: :write, superadmin: true

  tool "remove_feature_flag_account",
       "Remove an account from a feature flag's per-account override list by slug" do
    param(:id, :string, required: true, description: "Feature flag UUID")

    param(:account_slug, :string,
      required: true,
      description: "Account slug (e.g. \"acme-corp\")"
    )

    annotations(idempotentHint: true)

    run(fn %{id: id, account_slug: raw_slug}, state ->
      with_superadmin(state, fn ->
        slug = String.trim(raw_slug)

        with {:ok, flag} <- FeatureFlags.get_flag(id),
             {:ok, account} <- fetch_account(slug) do
          :ok = FeatureFlags.remove_account(flag, account.id)
          Result.ok(%{flag: flag_detail(flag)})
        else
          {:error, :not_found} -> Result.error("Feature flag not found")
          {:error, {:account_not_found, missing}} -> Result.error("Account not found: #{missing}")
        end
      end)
    end)
  end

  defp with_superadmin(state, fun) do
    if Scope.superadmin?(Context.current().scope) do
      {:ok, fun.(), state}
    else
      {:ok, Result.error("Superadmin access is required"), state}
    end
  end

  defp fetch_account(slug) do
    if String.contains?(slug, <<0>>) do
      {:error, {:account_not_found, slug}}
    else
      case Accounts.get_account_by_slug(slug) do
        %Account{} = account -> {:ok, account}
        nil -> {:error, {:account_not_found, slug}}
      end
    end
  end

  defp flag_summary(%Flag{} = flag) do
    %{
      id: flag.id,
      name: flag.name,
      description: flag.description,
      enabled: flag.enabled,
      account_count: flag.account_count,
      inserted_at: flag.inserted_at,
      updated_at: flag.updated_at
    }
  end

  defp flag_detail(%Flag{} = flag) do
    accounts = FeatureFlags.list_flag_accounts(flag)

    flag
    |> flag_summary()
    |> Map.merge(%{
      account_count: length(accounts),
      accounts: Enum.map(accounts, &account_map/1)
    })
  end

  defp account_map(%Account{} = account) do
    %{
      id: account.id,
      name: account.name,
      slug: account.slug,
      status: account.status
    }
  end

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
