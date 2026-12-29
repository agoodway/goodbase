defmodule GoodBase.MCP.AdminTools.Settings do
  @moduledoc """
  Optional superadmin MCP tools for reading and updating installation-wide app
  settings (`GoodBase.Settings`).

  Include this module in an admin MCP server's `components:`:

      defmodule MyApp.MCP.AdminServer do
        use GoodBase.MCP.Server,
          admin: true,
          name: "my-app-admin",
          version: "1.0.0",
          components: [GoodBase.MCP.AdminTools.Settings]
      end

  `list_settings` requires `mcp:read`; `update_setting` and `reset_setting`
  require `mcp:write`. Writes record `setting.updated` / `setting.reset` in
  `GoodBase.Audit` and refuse environment-locked settings. Every tool returns
  `"[REDACTED]"` for the values of secret and `redact: true` settings.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.Accounts.Scope
  alias GoodBase.MCP.{Context, Result}
  alias GoodBase.Settings
  alias GoodBase.Settings.{Catalog, Setting}

  access "list_settings", scope: :read, superadmin: true

  tool "list_settings",
       "List installation-wide settings grouped by source, including each setting's current value, origin, type, bounds, and whether an environment variable locks it" do
    param(:source, :string,
      description:
        "Optional source key to filter by (e.g. \"debug_log\", \"rate_limit\", \"cache\")"
    )

    annotations(readOnlyHint: true)

    run(fn args, state ->
      with_superadmin(state, fn _scope ->
        grouped = Catalog.grouped()

        case filter_sources(grouped, args[:source]) do
          {:ok, sources} ->
            Result.ok(%{sources: Enum.map(sources, &source_map/1)})

          {:error, message} ->
            Result.error(message)
        end
      end)
    end)
  end

  access "update_setting", scope: :write, superadmin: true

  tool "update_setting",
       "Save a superadmin override for an installation-wide setting and record it in the audit log. Fails for environment-locked settings" do
    param(:key, :string,
      required: true,
      description: "Setting key (\"<source>:<name>\", e.g. \"debug_log:enabled\")"
    )

    param(:value, :string,
      required: true,
      description:
        "New value as a string: \"true\" or \"false\" for booleans, whole number for integers, or text for strings"
    )

    annotations(idempotentHint: true)

    run(fn %{key: key, value: value}, state ->
      with_superadmin(state, fn scope ->
        case Settings.put(key, value, scope) do
          :ok ->
            {:ok, setting} = Catalog.fetch(key)
            Result.ok(%{setting: setting_map(setting)})

          {:error, :not_found} ->
            Result.error("Unknown setting: #{key}")

          {:error, :locked} ->
            Result.error(locked_message(key))

          {:error, message} when is_binary(message) ->
            Result.error("Invalid value for #{key}: #{message}")
        end
      end)
    end)
  end

  access "reset_setting", scope: :write, superadmin: true

  tool "reset_setting",
       "Remove a superadmin override for a setting so it falls back to config or its default, and record it in the audit log" do
    param(:key, :string, required: true, description: "Setting key (\"<source>:<name>\")")
    annotations(idempotentHint: true)

    run(fn %{key: key}, state ->
      with_superadmin(state, fn scope ->
        case Settings.reset(key, scope) do
          :ok ->
            {:ok, setting} = Catalog.fetch(key)
            Result.ok(%{setting: setting_map(setting)})

          {:error, :not_found} ->
            Result.error("Unknown setting: #{key}")

          {:error, :locked} ->
            Result.error(locked_message(key))

          {:error, message} when is_binary(message) ->
            Result.error("Cannot reset #{key}: #{message}")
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

  defp filter_sources(grouped, nil), do: {:ok, grouped}

  defp filter_sources(grouped, source_key) when is_binary(source_key) do
    case Enum.filter(grouped, fn {source, _settings} -> source.key() == source_key end) do
      [] ->
        available = Enum.map_join(grouped, ", ", fn {source, _} -> source.key() end)
        {:error, "Unknown settings source #{inspect(source_key)}; available: #{available}"}

      matches ->
        {:ok, matches}
    end
  end

  defp source_map({source, settings}) do
    %{
      key: source.key(),
      name: source.name(),
      settings: Enum.map(settings, &setting_map/1)
    }
  end

  defp setting_map(%Setting{} = setting) do
    %{
      key: setting.key,
      label: setting.label,
      group: setting.group,
      description: setting.description,
      type: Atom.to_string(setting.type),
      value: visible(setting, Settings.value(setting)),
      base_value: visible(setting, Settings.base_value(setting)),
      default: visible(setting, setting.default),
      origin: Atom.to_string(Settings.origin(setting)),
      locked: Settings.locked?(setting),
      env: setting.env,
      min: setting.min,
      max: setting.max,
      max_length: setting.max_length
    }
  end

  defp visible(setting, value),
    do: if(Setting.redacted?(setting), do: "[REDACTED]", else: value)

  defp locked_message(key) do
    case Catalog.fetch(key) do
      {:ok, %Setting{env: env}} when is_binary(env) ->
        "Setting #{key} is locked by the #{env} environment variable"

      _ ->
        "Setting #{key} is locked by the environment"
    end
  end
end
