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

  @type value :: boolean() | integer() | String.t()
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
  `{:error, message}` when `raw` is not a valid value.
  """
  @spec put(String.t(), term(), Scope.t()) ::
          :ok | {:error, :not_found | :locked | String.t()}
  def put(key, raw, %Scope{user: %{id: user_id}} = scope) do
    with {:ok, setting} <- fetch(key),
         :ok <- unlocked(setting),
         {:ok, value} <- Setting.cast(setting, raw) do
      old = value(setting)

      {:ok, :ok} =
        Repo.transact(fn ->
          Repo.insert!(
            %Override{key: key, value: %{"value" => value}, updated_by_id: user_id},
            on_conflict: {:replace, [:value, :updated_by_id, :updated_at]},
            conflict_target: :key
          )

          {:ok,
           Audit.log(scope, "setting.updated", {"setting", key},
             metadata: %{"old" => old, "new" => value}
           )}
        end)

      Cache.put(key, value)
    end
  end

  @doc """
  Deletes the override of the setting with `key`, if any, so it uses config
  or its default, and records it in the audit log.
  """
  @spec reset(String.t(), Scope.t()) :: :ok | {:error, :not_found | :locked}
  def reset(key, %Scope{} = scope) do
    with {:ok, setting} <- fetch(key), :ok <- unlocked(setting) do
      old = value(setting)

      {:ok, :ok} = Repo.transact(fn -> {:ok, delete_override(setting, old, scope)} end)

      Cache.delete(key)
    end
  end

  defp delete_override(%Setting{key: key} = setting, old, scope) do
    case Repo.delete_all(from o in Override, where: o.key == ^key) do
      {0, _} ->
        :ok

      {_count, _} ->
        Audit.log(scope, "setting.reset", {"setting", key},
          metadata: %{"old" => old, "new" => base_value(setting)}
        )
    end
  end

  defp fetch(key) do
    case Catalog.fetch(key) do
      {:ok, setting} -> {:ok, setting}
      :error -> {:error, :not_found}
    end
  end

  defp unlocked(setting), do: if(locked?(setting), do: {:error, :locked}, else: :ok)
end
