defmodule GoodBase.Settings do
  @moduledoc """
  Installation-wide settings that superadmins change at `/admin/settings`
  without a deploy.

  Each setting in the catalog (`GoodBase.Settings.Catalog`) declares its type
  and default (`GoodBase.Settings.Setting`). Read one with:

      GoodBase.Settings.get("brand:name")

  A value comes from the first of:

    1. the environment: when the setting names an `env` variable and it is
       set, the configured value (which `runtime.exs` reads from it) wins and
       the admin screen shows the setting as locked;
    2. a superadmin's override, stored in `app_settings`;
    3. config, at the setting's `config` path;
    4. the setting's default.

  A configured value that is not valid for the setting's type is skipped.
  Reads come from `GoodBase.Settings.Cache` and never query the database.
  A user app adds settings with a `GoodBase.Settings.Source` listed in
  `config :goodbase, GoodBase.Settings, sources: [...]`.
  """
  import Ecto.Query

  alias GoodBase.Accounts.Scope
  alias GoodBase.{Audit, Repo}
  alias GoodBase.Settings.{Cache, Catalog, Override, Setting}

  @type value :: boolean() | number() | String.t() | map() | list()
  @type origin :: :env | :override | :config | :default

  @doc "The value of the setting with `key`. Raises `ArgumentError` for a key outside the catalog."
  @spec get(String.t()) :: value()
  def get(key) when is_binary(key), do: key |> Catalog.fetch!() |> value()

  @doc "The value of `setting`."
  @spec value(Setting.t()) :: value()
  def value(%Setting{} = setting), do: setting |> resolve() |> elem(0)

  @doc "Where the value of `setting` comes from."
  @spec origin(Setting.t()) :: origin()
  def origin(%Setting{} = setting), do: setting |> resolve() |> elem(1)

  @doc "The value of `setting` without its override: config, or the default."
  @spec base_value(Setting.t()) :: value()
  def base_value(%Setting{} = setting) do
    case configured(setting) do
      {:ok, value} -> value
      :error -> setting.default
    end
  end

  @doc "Whether the environment sets `setting`, so an override cannot."
  @spec locked?(Setting.t()) :: boolean()
  def locked?(%Setting{env: nil}), do: false
  def locked?(%Setting{env: env}), do: System.get_env(env) not in [nil, ""]

  defp resolve(setting) do
    cond do
      locked?(setting) ->
        {base_value(setting), :env}

      match?({:ok, _}, Cache.fetch(setting.key)) ->
        {:ok, value} = Cache.fetch(setting.key)
        {value, :override}

      match?({:ok, _}, configured(setting)) ->
        {:ok, value} = configured(setting)
        {value, :config}

      true ->
        {setting.default, :default}
    end
  end

  defp configured(%Setting{config: [app, key | path]} = setting) do
    found =
      Enum.reduce_while(path, Application.fetch_env(app, key), fn
        step, {:ok, config} when is_list(config) ->
          {:cont, Keyword.fetch(config, step)}

        _step, _other ->
          {:halt, :error}
      end)

    with {:ok, raw} <- found,
         {:ok, value} <- Setting.cast(setting, raw),
         do: {:ok, value},
         else: (_ -> :error)
  end

  defp configured(%Setting{}), do: :error

  @doc """
  Saves `raw`, a value or the string a form submits, as the override of the
  setting with `key`, as the scope's user, and records it in the audit log.

  Returns `{:error, :locked}` when the environment sets the setting, and
  `{:error, message}` when `raw` is not a valid value or fails the source's
  cross-setting validation.
  """
  @spec put(String.t(), term(), Scope.t()) ::
          :ok | {:error, :not_found | :locked | String.t()}
  def put(key, raw, %Scope{user: %{id: _user_id}} = scope) do
    put_many([{key, raw}], scope)
  end

  @doc """
  Deletes the override of the setting with `key`, if any, so it uses config
  or its default, and records it in the audit log.

  Returns `{:error, :locked}` when the environment sets the setting, and
  `{:error, message}` when resetting would fail the source's cross-setting
  validation.
  """
  @spec reset(String.t(), Scope.t()) :: :ok | {:error, :not_found | :locked | String.t()}
  def reset(key, %Scope{user: %{id: _user_id}} = scope) do
    put_many([{key, :reset}], scope)
  end

  @doc """
  Atomically applies a list (or map) of `{key, raw_or_reset}` changes as the
  scope's user.

  Pass `:reset` to drop an override and fall back to config or the default, or
  a value (or submitted form string) to save an override. Runs each affected
  source's optional `validate/2` callback against the full proposed post-change
  values before committing in one transaction and updating the cache once.
  """
  @spec put_many([{String.t(), term()}] | %{String.t() => term()}, Scope.t()) ::
          :ok | {:error, :not_found | :locked | String.t()}
  def put_many(changes, %Scope{user: %{id: user_id}} = scope)
      when is_list(changes) or is_map(changes) do
    change_list = Enum.to_list(changes)

    with {:ok, prepared} <- prepare_changes(change_list),
         :ok <- validate_sources(prepared, scope) do
      persist_changes(prepared, user_id, scope)
    end
  end

  defp prepare_changes(changes) do
    Enum.reduce_while(changes, {:ok, []}, fn {key, raw}, {:ok, acc} ->
      case prepare_change(key, raw) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp prepare_change(key, :reset) do
    with {:ok, source, setting} <- fetch_with_source(key),
         :ok <- unlocked(setting) do
      {:ok, {source, setting, :reset, base_value(setting)}}
    end
  end

  defp prepare_change(key, raw) do
    with {:ok, source, setting} <- fetch_with_source(key),
         :ok <- unlocked(setting),
         {:ok, value} <- Setting.cast(setting, raw) do
      {:ok, {source, setting, {:put, value}, value}}
    end
  end

  defp validate_sources([], _scope), do: :ok

  defp validate_sources(prepared, scope) do
    prepared
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.reduce_while(:ok, fn {source, entries}, :ok ->
      case validate_source(source, entries, scope) do
        :ok -> {:cont, :ok}
        {:error, _message} = error -> {:halt, error}
      end
    end)
  end

  defp validate_source(source, entries, scope) do
    Code.ensure_loaded(source)

    if function_exported?(source, :validate, 2) do
      overrides =
        Map.new(entries, fn {_source, setting, _op, proposed} -> {setting.key, proposed} end)

      proposed_values =
        Map.new(source.settings(), fn setting ->
          {setting.key, Map.get(overrides, setting.key, value(setting))}
        end)

      source.validate(proposed_values, scope)
    else
      :ok
    end
  end

  defp persist_changes([], _user_id, _scope), do: :ok

  defp persist_changes(prepared, user_id, scope) do
    {:ok, cache_ops} =
      Repo.transact(fn ->
        ops =
          Enum.map(prepared, fn {_source, setting, op, _proposed} ->
            apply_db_change(setting, op, user_id, scope)
          end)

        {:ok, ops}
      end)

    Cache.apply_changes(cache_ops)
  end

  defp apply_db_change(%Setting{key: key} = setting, {:put, new_value}, user_id, scope) do
    old = value(setting)

    opts = if Setting.redacted?(setting), do: [log: false, telemetry_event: nil], else: []

    Repo.insert!(
      %Override{key: key, value: %{"value" => new_value}, updated_by_id: user_id},
      opts ++
        [on_conflict: {:replace, [:value, :updated_by_id, :updated_at]}, conflict_target: :key]
    )

    :ok =
      Audit.log(scope, "setting.updated", {"setting", key},
        metadata: audit_values(setting, old, new_value)
      )

    {:put, key, new_value}
  end

  defp apply_db_change(%Setting{key: key} = setting, :reset, _user_id, scope) do
    old = value(setting)
    :ok = delete_override(setting, old, scope)
    {:delete, key}
  end

  defp delete_override(%Setting{key: key} = setting, old, scope) do
    case Repo.delete_all(from o in Override, where: o.key == ^key) do
      {0, _} ->
        :ok

      {_count, _} ->
        Audit.log(scope, "setting.reset", {"setting", key},
          metadata: audit_values(setting, old, base_value(setting))
        )
    end
  end

  defp audit_values(setting, old, new) do
    if Setting.redacted?(setting),
      do: %{"old" => "[REDACTED]", "new" => "[REDACTED]"},
      else: %{"old" => old, "new" => new}
  end

  defp fetch_with_source(key) do
    case Catalog.fetch_with_source(key) do
      {:ok, source, setting} -> {:ok, source, setting}
      :error -> {:error, :not_found}
    end
  end

  defp unlocked(setting), do: if(locked?(setting), do: {:error, :locked}, else: :ok)
end
