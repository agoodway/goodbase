defmodule GoodBase.AccountProfiles.Store do
  @moduledoc """
  Internal profile persistence. Operator changes go through AccountProfiles for
  authorization, preview and audit. Writers serialize on the configuration row.
  """
  import Ecto.Query
  alias GoodBase.AccountProfiles.{Assignment, Command, Config, Override, Profile}
  alias GoodBase.Accounts.Account
  alias GoodBase.Repo

  @doc "Serialize profile writers inside a transaction."
  def lock!, do: Repo.one!(from c in Config, where: c.id == 1, lock: "FOR UPDATE")

  @doc "Keep configuration stable while allowing concurrent financial decisions."
  def lock_shared!, do: Repo.one!(from c in Config, where: c.id == 1, lock: "FOR SHARE")

  defp selection(id) do
    from c in Config,
      left_join: a in Assignment,
      on: a.account_id == ^id,
      left_join: p in Profile,
      on:
        a.profile_id == p.id or
          (is_nil(a.account_id) and p.key == fragment("?->>'default'", c.snapshot)),
      where: c.id == 1
  end

  @doc "Read an account’s explicit or default profile."
  def profile(id), do: Repo.one(from [_, _, p] in selection(id), select: p)

  @doc "Read all policy layers from one statement snapshot, excluding expired rows."
  def layers(id, at) do
    rows =
      Repo.all(
        from [c, a, p] in selection(id),
          left_join: o in Override,
          on:
            (is_nil(o.account_id) and is_nil(o.profile_id)) or
              (o.profile_id == p.id and p.ownership != "managed") or
              (o.account_id == ^id and (is_nil(o.expires_at) or o.expires_at > ^at)),
          order_by: o.id,
          select: {c, a, p, o}
      )

    build_layers(rows)
  end

  @doc "Load account policy in batches under the preview writer lock."
  def preview_layers(ids, at) do
    ids
    |> Enum.chunk_every(500)
    |> Enum.flat_map(fn batch ->
      rows =
        preview_rows(batch, at)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      for id <- batch, Map.has_key?(rows, id), do: {id, build_layers(rows[id])}
    end)
  end

  defp preview_rows(batch, at) do
    Repo.all(
      from account in Account,
        join: c in Config,
        on: c.id == 1,
        left_join: a in Assignment,
        on: a.account_id == account.id,
        left_join: p in Profile,
        on:
          a.profile_id == p.id or
            (is_nil(a.account_id) and p.key == fragment("?->>'default'", c.snapshot)),
        left_join: o in Override,
        on:
          (is_nil(o.account_id) and is_nil(o.profile_id)) or
            (o.profile_id == p.id and p.ownership != "managed") or
            (o.account_id == account.id and (is_nil(o.expires_at) or o.expires_at > ^at)),
        where: account.id in ^batch,
        order_by: o.id,
        select: {account.id, {c, a, p, o}}
    )
  end

  defp build_layers([{config, assignment, profile, _} | _] = rows) do
    base = %{
      profile_id: profile && profile.id,
      financial_revisions: %{},
      locks: config.snapshot["locks"] || %{},
      installation: config.snapshot["values"] || %{},
      profile_file: if(profile, do: profile.values, else: %{}),
      temporary: %{},
      permanent: %{},
      profile_admin: %{},
      global: %{},
      next_transition: nil,
      revision: digest({config.generation, assignment, profile, Enum.map(rows, &elem(&1, 3))})
    }

    Enum.reduce(rows, base, fn {_, _, _, o}, acc ->
      layer(o, financial_revision(o, acc))
    end)
  end

  defp financial_revision(%{key: "spending.monthly." <> _} = o, acc) do
    entry = {o.id, o.revision, o.expires_at}

    update_in(
      acc.financial_revisions,
      &Map.update(&1, o.key, [entry], fn entries -> [entry | entries] end)
    )
  end

  defp financial_revision(_, acc), do: acc

  defp digest(term),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic])) |> Base.encode16()

  defp layer(nil, acc), do: acc

  defp layer(%{expires_at: expiry} = o, acc) when not is_nil(expiry) do
    next =
      if is_nil(acc.next_transition) or DateTime.before?(expiry, acc.next_transition),
        do: expiry,
        else: acc.next_transition

    put_in(%{acc | next_transition: next}, [:temporary, o.key], Map.fetch!(o.value, "value"))
  end

  defp layer(o, acc) do
    layer =
      cond do
        o.account_id -> :permanent
        o.profile_id -> :profile_admin
        true -> :global
      end

    put_in(acc, [layer, o.key], Map.fetch!(o.value, "value"))
  end

  @doc "Execute an internal lifecycle write inside the authorized command transaction."
  def change(%Command{} = command) do
    Repo.transact(fn ->
      config = lock!()
      dispatch(command, config.snapshot["default"])
    end)
  end

  @doc "Stage a lifecycle command under the caller's existing preview or writer lock."
  def stage(%Command{} = cmd), do: dispatch(cmd, Config.current().snapshot["default"])

  defp dispatch(%{action: "create"} = cmd, _), do: create(cmd, cmd.values || %{})

  defp dispatch(%{action: "clear_assignment"} = cmd, _) do
    with {:ok, ids} <- targets(cmd) do
      Repo.delete_all(from a in Assignment, where: a.account_id in ^ids)
      {:ok, length(ids)}
    end
  end

  defp dispatch(cmd, default) do
    with {:ok, p} <- fetch(cmd.profile_id), do: mutate(cmd.action, p, cmd, default)
  end

  defp fetch(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id), %Profile{} = p <- Repo.get(Profile, uuid) do
      {:ok, p}
    else
      _ -> {:error, :not_found}
    end
  end

  defp create(cmd, values) do
    with true <- Config.valid_name?(cmd.key) and Config.valid_name?(cmd.label),
         :ok <- Config.validate(values),
         nil <- Repo.get_by(Profile, key: cmd.key) do
      Repo.insert(%Profile{key: cmd.key, label: cmd.label, values: values})
    else
      false -> {:error, :invalid_profile}
      %Profile{} -> {:error, :duplicate_key}
      error -> error
    end
  end

  defp mutate("duplicate", p, cmd, _), do: create(cmd, effective(p))

  defp mutate("recover", %{state: "orphaned"} = p, _, _) do
    values = effective(p)
    reset(p)
    revise(p, ownership: "custom", state: "active", values: values)
  end

  defp mutate(action, p, cmd, _) when action in ["assign", "bulk_assign"] do
    with :ok <- active(p), {:ok, ids} <- targets(cmd) do
      Enum.each(ids, fn id ->
        Repo.insert!(%Assignment{account_id: id, profile_id: p.id},
          conflict_target: :account_id,
          on_conflict: [
            set: [profile_id: p.id, updated_at: DateTime.utc_now()],
            inc: [revision: 1]
          ]
        )
      end)

      {:ok, length(ids)}
    end
  end

  defp mutate(_, %{state: "orphaned"}, _, _), do: {:error, :inactive_profile}

  defp mutate("reset", %{ownership: "customizable"} = p, _, _) do
    reset(p)
    revise(p, [])
  end

  defp mutate(_, %{ownership: mode}, _, _) when mode != "custom", do: {:error, :file_owned}

  defp mutate("edit", p, cmd, _) do
    label = cmd.label || p.label

    values = cmd.values || p.values

    with :ok <- Config.validate(values) do
      if Config.valid_name?(label),
        do: revise(p, label: label, values: values),
        else: {:error, :invalid_profile}
    end
  end

  defp mutate("reset", p, _, _) do
    reset(p)
    revise(p, values: %{})
  end

  defp mutate(action, %{key: key}, _, key) when action in ["delete", "archive"],
    do: {:error, :replacement_required}

  defp mutate("archive", p, _, _), do: revise(p, state: "archived")
  defp mutate("restore", p, _, _), do: revise(p, state: "active")

  defp mutate("delete", p, cmd, _) do
    assignments = from a in Assignment, where: a.profile_id == ^p.id

    if Repo.exists?(assignments) do
      with true <- not is_nil(cmd.replacement_id) and cmd.replacement_id != p.id,
           {:ok, replacement} <- fetch(cmd.replacement_id),
           :ok <- active(replacement) do
        Repo.update_all(assignments,
          set: [profile_id: replacement.id, updated_at: DateTime.utc_now()],
          inc: [revision: 1]
        )

        Repo.delete(p)
      else
        false -> {:error, :assigned}
        error -> error
      end
    else
      Repo.delete(p)
    end
  end

  defp mutate(_, _, _, _), do: {:error, :invalid_action}

  defp effective(p) do
    Repo.all(from o in Override, where: o.profile_id == ^p.id)
    |> Enum.reduce(p.values, fn o, acc -> Map.put(acc, o.key, Map.fetch!(o.value, "value")) end)
  end

  defp reset(p), do: Repo.delete_all(from o in Override, where: o.profile_id == ^p.id)

  defp revise(p, attrs),
    do: Repo.update(Ecto.Changeset.change(p, [revision: p.revision + 1] ++ attrs))

  defp active(%{state: "active"}), do: :ok
  defp active(_), do: {:error, :inactive_profile}

  defp targets(cmd) do
    ids = Enum.uniq(List.wrap(cmd.account_id) ++ cmd.account_ids)

    if ids != [] and Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))) and
         Repo.aggregate(from(a in Account, where: a.id in ^ids), :count) == length(ids),
       do: {:ok, ids},
       else: {:error, :invalid_accounts}
  end
end
