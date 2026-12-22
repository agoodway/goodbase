defmodule GoodBase.AccountProfiles.Commands do
  @moduledoc "Preview changes inside a rolled-back savepoint. Applying repeats the same evaluation under the policy writer lock."
  import Ecto.Query

  alias GoodBase.AccountProfiles.{Assignment, Changes, Command, History, Preview, Profile, Store}
  alias GoodBase.Accounts.Account
  alias GoodBase.{FeatureFlags, Repo}
  alias GoodBase.Spending.Ledger

  @system_actor_format ~r/\A[a-z][a-z0-9_.-]{0,62}\z/
  @max_reason_bytes 255

  @doc "Evaluate the proposed command and roll back the speculative writes."
  def preview(scope, cmd), do: run(scope, cmd, :preview)

  @doc "Apply a command only if its preview token still matches."
  def apply_change(scope, cmd, token) when is_binary(token), do: run(scope, cmd, token)
  def apply_change(_, _, _), do: {:error, :stale_preview}

  @doc "Assign an active profile by key for a system or service actor, preserving account overrides."
  def assign_system(account_id, profile_key, opts) when is_list(opts) do
    with {:ok, uuid} <- cast_account_id(account_id),
         {:ok, key} <- validate_profile_key(profile_key),
         {:ok, {actor, reason, metadata}} <- validate_system_opts(opts) do
      Repo.transact(fn -> do_assign_system(uuid, key, actor, reason, metadata) end,
        timeout: 60_000
      )
    end
  end

  def assign_system(_, _, _), do: {:error, :invalid_input}

  @doc "Clear an account's explicit profile assignment for a system or service actor, preserving overrides."
  def clear_system_assignment(account_id, opts) when is_list(opts) do
    with {:ok, uuid} <- cast_account_id(account_id),
         {:ok, {actor, reason, metadata}} <- validate_system_opts(opts) do
      Repo.transact(fn -> do_clear_system_assignment(uuid, actor, reason, metadata) end,
        timeout: 60_000
      )
    end
  end

  def clear_system_assignment(_, _), do: {:error, :invalid_input}

  defp do_assign_system(account_id, profile_key, actor, reason, metadata) do
    _config = Store.lock!()

    with :ok <- ensure_account_exists(account_id),
         {:ok, profile} <- fetch_active_profile(profile_key) do
      case Repo.get(Assignment, account_id) do
        %Assignment{profile_id: profile_id} when profile_id == profile.id ->
          {:ok,
           %{
             account_id: account_id,
             profile_id: profile.id,
             profile_key: profile.key,
             changed?: false
           }}

        previous ->
          persist_system_assignment(account_id, profile, previous, actor, reason, metadata)
      end
    end
  end

  defp persist_system_assignment(account_id, profile, previous, actor, reason, metadata) do
    prev_profile = previous && Repo.get(Profile, previous.profile_id)

    Repo.insert!(%Assignment{account_id: account_id, profile_id: profile.id},
      conflict_target: :account_id,
      on_conflict: [
        set: [profile_id: profile.id, updated_at: DateTime.utc_now()],
        inc: [revision: 1]
      ]
    )

    :ok =
      History.record_system(actor, "assign", account_id, %{
        profile_id: profile.id,
        profile_key: profile.key,
        previous_profile_id: previous && previous.profile_id,
        previous_profile_key: prev_profile && prev_profile.key,
        reason: reason,
        metadata: metadata
      })

    {:ok,
     %{
       account_id: account_id,
       profile_id: profile.id,
       profile_key: profile.key,
       changed?: true
     }}
  end

  defp do_clear_system_assignment(account_id, actor, reason, metadata) do
    _config = Store.lock!()

    with :ok <- ensure_account_exists(account_id) do
      case Repo.get(Assignment, account_id) do
        nil ->
          {:ok, %{account_id: account_id, profile_id: nil, changed?: false}}

        %Assignment{} = previous ->
          prev_profile = Repo.get(Profile, previous.profile_id)
          Repo.delete_all(from a in Assignment, where: a.account_id == ^account_id)

          :ok =
            History.record_system(actor, "clear_assignment", account_id, %{
              profile_id: nil,
              profile_key: nil,
              previous_profile_id: previous.profile_id,
              previous_profile_key: prev_profile && prev_profile.key,
              reason: reason,
              metadata: metadata
            })

          {:ok, %{account_id: account_id, profile_id: nil, changed?: true}}
      end
    end
  end

  defp cast_account_id(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_account}
    end
  end

  defp cast_account_id(_), do: {:error, :invalid_account}

  defp validate_profile_key(key) when is_binary(key) do
    if String.trim(key) != "", do: {:ok, key}, else: {:error, :not_found}
  end

  defp validate_profile_key(_), do: {:error, :not_found}

  defp validate_system_opts(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, actor} <- validate_system_actor(Keyword.get(opts, :actor)),
           {:ok, reason} <- validate_system_reason(Keyword.get(opts, :reason)),
           {:ok, metadata} <- validate_system_metadata(Keyword.get(opts, :metadata, %{})) do
        {:ok, {actor, reason, metadata}}
      end
    else
      {:error, :invalid_input}
    end
  end

  defp validate_system_actor({kind, name})
       when kind in [:system, :service] and is_binary(name) do
    if Regex.match?(@system_actor_format, name) and Ecto.UUID.cast(name) == :error do
      {:ok, {kind, name}}
    else
      {:error, :invalid_actor}
    end
  end

  defp validate_system_actor(_), do: {:error, :invalid_actor}

  defp validate_system_reason(reason) when is_binary(reason) do
    trimmed = String.trim(reason)

    if trimmed != "" and byte_size(trimmed) <= @max_reason_bytes do
      {:ok, trimmed}
    else
      {:error, :invalid_reason}
    end
  end

  defp validate_system_reason(_), do: {:error, :invalid_reason}

  defp validate_system_metadata(meta) when is_map(meta) and not is_struct(meta) do
    if valid_json_map?(meta) and match?({:ok, _}, Jason.encode(meta)) do
      {:ok, meta}
    else
      {:error, :invalid_metadata}
    end
  end

  defp validate_system_metadata(_), do: {:error, :invalid_metadata}

  defp valid_json_map?(map) do
    Enum.all?(map, fn {k, v} -> is_binary(k) and valid_json_value?(v) end)
  end

  defp valid_json_value?(v)
       when is_binary(v) or is_integer(v) or is_float(v) or is_boolean(v) or is_nil(v),
       do: true

  defp valid_json_value?(v) when is_list(v), do: Enum.all?(v, &valid_json_value?/1)
  defp valid_json_value?(v) when is_map(v) and not is_struct(v), do: valid_json_map?(v)
  defp valid_json_value?(_), do: false

  defp ensure_account_exists(account_id) do
    if Repo.exists?(from a in Account, where: a.id == ^account_id),
      do: :ok,
      else: {:error, :invalid_account}
  end

  defp fetch_active_profile(profile_key) do
    case Repo.get_by(Profile, key: profile_key) do
      nil -> {:error, :not_found}
      %Profile{state: "active"} = profile -> {:ok, profile}
      %Profile{} -> {:error, :inactive_profile}
    end
  end

  defp run(scope, %Command{} = cmd, token) do
    with :ok <- FeatureFlags.authorize_superadmin(scope),
         true <- cmd.action in Command.actions(),
         :ok <- Changes.validate_target(cmd) do
      Repo.transact(fn -> evaluate(scope, cmd, token) end, timeout: 60_000)
    else
      false -> {:error, :invalid_action}
      error -> error
    end
  end

  defp run(_, _, _), do: {:error, :invalid_input}

  defp evaluate(scope, cmd, token) do
    config =
      if token == :preview do
        Repo.query!("SELECT pg_advisory_xact_lock(502305, 1)")
        Store.lock_shared!()
      else
        Store.lock!()
      end

    with :ok <- FeatureFlags.authorize_superadmin(scope) do
      at = Ledger.now()
      state = Preview.capture(cmd, config, at)
      Repo.query!("SAVEPOINT account_profile_preview")

      with {:ok, result} <- Changes.execute(cmd, scope.user.id, at),
           preview = Preview.compare(scope, cmd, state, at),
           :ok <- still_current(state, cmd) do
        finish(token, preview, scope, cmd, result, state)
      else
        {:error, _} when is_binary(token) -> {:error, :stale_preview}
        error -> error
      end
    end
  end

  defp still_current(state, cmd) do
    now = Ledger.now()
    deadlines = [cmd.expires_at | Enum.map(state.rows, fn {_, row} -> row.next_transition end)]

    if Enum.any?(deadlines, &(&1 && not DateTime.after?(&1, now))),
      do: {:error, :stale_preview},
      else: :ok
  end

  defp finish(:preview, preview, _, _, _, _) do
    Repo.query!("ROLLBACK TO SAVEPOINT account_profile_preview")
    Repo.query!("RELEASE SAVEPOINT account_profile_preview")
    {:ok, preview}
  end

  defp finish(token, %{token: token}, scope, cmd, result, state),
    do: History.record(scope, cmd, result, state)

  defp finish(_, _, _, _, _, _), do: {:error, :stale_preview}
end
