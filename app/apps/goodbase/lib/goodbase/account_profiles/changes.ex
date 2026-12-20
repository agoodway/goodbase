defmodule GoodBase.AccountProfiles.Changes do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.AccountProfiles.{Catalog, Config, History, Operation, Override, Profile, Store}
  alias GoodBase.Accounts.Account
  alias GoodBase.Repo

  @lifecycle ~w(create edit reset duplicate archive restore recover delete assign bulk_assign clear_assignment)
  @assignments ~w(assign bulk_assign clear_assignment)
  @temporary ~w(set_temporary replace_temporary cancel_temporary)
  @reset ~w(reset_override cancel_temporary reset_global reset_policy)
  @account ~w(set_permanent reset_override set_temporary replace_temporary cancel_temporary)

  @doc "Sorted, distinct accounts selected by the operator."
  def ids(cmd), do: Enum.uniq(List.wrap(cmd.account_id) ++ cmd.account_ids) |> Enum.sort()

  @doc "Reject ambiguous targets before capturing a preview."
  def validate_target(%{action: action, account_ids: ids})
      when ids != [] and action not in @assignments, do: {:error, :invalid_target}

  def validate_target(%{action: "mark_reviewed", account_id: a, profile_id: p})
      when not is_nil(a) or not is_nil(p), do: {:error, :invalid_target}

  def validate_target(_), do: :ok

  @doc "Stage one validated change under the caller’s policy writer lock."
  def execute(%{action: action, account_id: account, account_ids: accounts}, _, _)
      when action in @lifecycle and action not in @assignments and
             (not is_nil(account) or accounts != []),
      do: {:error, :invalid_target}

  def execute(%{action: action} = cmd, _, _) when action in @lifecycle do
    with {:ok, result} <- Store.stage(cmd) do
      if action in @assignments and is_list(cmd.retain_keys) do
        Repo.delete_all(
          from o in Override, where: o.account_id in ^ids(cmd) and o.key not in ^cmd.retain_keys
        )
      end

      {:ok, History.plain(result)}
    end
  end

  def execute(%{action: "mark_reviewed", key: key}, actor, _) do
    with {:ok, %{operation: %Operation{} = op}} <- Catalog.fetch(key) do
      row = %{key: key, fingerprint: Operation.fingerprint(op), actor_id: Ecto.UUID.dump!(actor)}

      Repo.insert_all("account_profile_reviews", [row],
        on_conflict: {:replace, [:actor_id, :fingerprint]},
        conflict_target: :key
      )

      {:ok, Map.delete(row, :actor_id)}
    else
      _ -> {:error, :unknown_operation}
    end
  end

  def execute(%{action: "update_alert_policy"} = cmd, actor, at),
    do: write(%{cmd | key: "alerts"}, actor, at)

  def execute(cmd, actor, at), do: write(cmd, actor, at)

  defp write(cmd, actor, at) do
    with :ok <- target(cmd), :ok <- validate(cmd, at) do
      query = overrides(cmd)
      row = Repo.one(query)
      active = row && row.expires_at && DateTime.after?(row.expires_at, at)

      cond do
        cmd.action == "set_temporary" && active ->
          {:error, :temporary_exists}

        cmd.action in ~w(replace_temporary cancel_temporary) && !active ->
          {:error, :missing_temporary}

        cmd.action in @reset ->
          {count, _} = Repo.delete_all(query)
          {:ok, %{count: count}}

        true ->
          persist(row, cmd, actor)
      end
    end
  end

  defp persist(row, cmd, actor) do
    row =
      row ||
        %Override{
          key: cmd.key,
          account_id: cmd.account_id,
          profile_id: cmd.profile_id,
          revision: 0
        }

    expiry = if cmd.action in @temporary, do: Ecto.Type.cast!(:utc_datetime_usec, cmd.expires_at)

    saved =
      row
      |> Ecto.Changeset.change(
        actor_id: actor,
        value: %{"value" => cmd.value},
        expires_at: expiry,
        internal: cmd.internal,
        reason: cmd.reason,
        revision: row.revision + 1
      )
      |> Repo.insert_or_update!()

    {:ok, History.plain(saved)}
  end

  defp validate(cmd, at) do
    cond do
      not Config.valid_name?(cmd.key) ->
        {:error, :invalid_key}

      cmd.action in @reset ->
        :ok

      not valid_expiry?(cmd, at) ->
        {:error, :invalid_expiry}

      cmd.action in @account and not Config.valid_name?(cmd.reason) ->
        {:error, :reason_required}

      true ->
        Catalog.validate(cmd.key, cmd.value)
    end
  end

  defp valid_expiry?(%{action: action, expires_at: expiry}, at) when action in @temporary,
    do: is_struct(expiry, DateTime) and DateTime.after?(expiry, at)

  defp valid_expiry?(cmd, _), do: is_nil(cmd.expires_at)

  defp target(cmd) do
    cond do
      cmd.account_id && cmd.profile_id ->
        {:error, :invalid_target}

      cmd.action in ~w(set_global reset_global) and not is_nil(cmd.account_id || cmd.profile_id) ->
        {:error, :invalid_target}

      cmd.action in @account and is_nil(cmd.account_id) ->
        {:error, :invalid_target}

      true ->
        check_target(cmd.account_id, cmd.profile_id)
    end
  end

  defp check_target(nil, nil), do: :ok
  defp check_target(nil, id), do: editable(Repo.get(Profile, id))
  defp check_target(id, nil), do: if(Repo.get(Account, id), do: :ok, else: {:error, :not_found})

  defp editable(nil), do: {:error, :not_found}
  defp editable(%{state: state}) when state != "active", do: {:error, :inactive_profile}
  defp editable(%{ownership: "managed"}), do: {:error, :file_owned}
  defp editable(_), do: :ok

  defp overrides(cmd) do
    base =
      from o in Override,
        where: o.key == ^cmd.key and is_nil(o.expires_at) == ^(cmd.action not in @temporary)

    cond do
      cmd.account_id -> from o in base, where: o.account_id == ^cmd.account_id
      cmd.profile_id -> from o in base, where: o.profile_id == ^cmd.profile_id
      true -> from o in base, where: is_nil(o.account_id) and is_nil(o.profile_id)
    end
  end
end
