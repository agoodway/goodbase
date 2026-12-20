defmodule GoodBase.AccountProfiles.Reconciler do
  @moduledoc """
  Release-only import. Inspect dry_run/1, then pass the observed generation
  to apply/2. Restoring an orphan requires its key in the reviewed option.
  Nodes never import their local file on startup or shutdown.
  """
  import Kernel, except: [apply: 2]
  import Ecto.Query
  alias GoodBase.AccountProfiles.{Assignment, Config, Override, Profile, Store}
  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Spending.Categories

  @empty %{"default" => nil, "values" => %{}, "locks" => %{}, "profiles" => %{}}

  @doc "Compare a proposed snapshot with the active generation without writing."
  def dry_run(opts \\ Config.configured()) do
    with :ok <- categories(), {:ok, snapshot} <- Config.parse(opts) do
      {:ok, diff(Config.current(), snapshot)}
    end
  end

  @doc "Activate the reviewed snapshot only if the current generation matches."
  def apply(expected_generation, opts \\ Config.configured()) do
    Repo.transact(fn ->
      current = Store.lock!()

      with true <- expected_generation == current.generation,
           :ok <- categories(),
           {:ok, snapshot} <- Config.parse(opts) do
        changes = diff(current, snapshot)
        reconcile(current, changes, Keyword.get(opts, :reviewed, []))
      else
        false -> {:error, :stale_generation}
        error -> error
      end
    end)
  end

  defp categories do
    registered = Enum.map(Categories.all(), &"spending.monthly.category.#{&1}")

    result =
      Repo.query!(
        """
          SELECT key FROM (
            SELECT jsonb_object_keys(snapshot->'locks') AS key FROM account_profile_config
            UNION ALL SELECT jsonb_object_keys(snapshot->'values') FROM account_profile_config
            UNION ALL SELECT jsonb_object_keys(entry.value->'values') FROM account_profile_config,
              LATERAL jsonb_each(snapshot->'profiles') entry
            UNION ALL SELECT jsonb_object_keys("values") FROM account_profiles
            UNION ALL SELECT key FROM account_profile_overrides WHERE expires_at IS NULL OR expires_at > clock_timestamp()
          ) stored WHERE key LIKE 'spending.monthly.category.%' AND NOT key = ANY($1::text[]) LIMIT 1
        """,
        [registered]
      )

    case result.rows do
      [] -> :ok
      [[key]] -> {:error, {:unknown_key, key}}
    end
  end

  defp diff(current, snapshot) do
    before = Map.merge(@empty, current.snapshot)
    prior = before["profiles"]
    desired = snapshot["profiles"]
    old = Map.keys(prior) |> Enum.sort()
    new = Map.keys(desired) |> Enum.sort()

    %{
      generation: current.generation,
      before: before,
      after: snapshot,
      added: new -- old,
      removed: old -- new,
      changed: Enum.filter(new, &(Map.has_key?(prior, &1) and prior[&1] != desired[&1]))
    }
  end

  defp reconcile(_, %{before: same, after: same} = changes, _), do: {:ok, changes}

  defp reconcile(current, changes, reviewed) do
    profiles = Map.new(Repo.all(Profile), &{&1.key, &1})
    old_default = changes.before["default"]
    retiring = old_default in changes.removed

    cond do
      retiring and is_nil(changes.after["default"]) ->
        {:error, :replacement_required}

      Enum.any?(changes.added, &match?(%{ownership: "custom"}, profiles[&1])) ->
        {:error, :key_conflict}

      Enum.any?(changes.added, &(Map.has_key?(profiles, &1) and &1 not in reviewed)) ->
        {:error, :review_required}

      managed_overrides?(changes.after["profiles"], profiles) ->
        {:error, :reset_overrides_first}

      true ->
        if retiring, do: preserve_default(profiles[old_default])
        generation = current.generation + 1
        Enum.each(changes.removed, &orphan(profiles[&1], generation))

        Enum.each(
          changes.added ++ changes.changed,
          &upsert(profiles[&1], &1, changes.after["profiles"][&1], generation)
        )

        Repo.update!(
          Ecto.Changeset.change(current, generation: generation, snapshot: changes.after)
        )

        {:ok, %{changes | generation: generation}}
    end
  end

  defp managed_overrides?(entries, profiles) do
    ids =
      for {key, %{"ownership" => "managed"}} <- entries,
          Map.has_key?(profiles, key),
          do: profiles[key].id

    Repo.exists?(from o in Override, where: o.profile_id in ^ids)
  end

  defp preserve_default(profile) do
    now = DateTime.utc_now()

    implicit =
      from a in Account,
        left_join: x in Assignment,
        on: x.account_id == a.id,
        where: is_nil(x.account_id),
        select: %{
          account_id: a.id,
          profile_id: type(^profile.id, :binary_id),
          inserted_at: type(^now, :utc_datetime_usec),
          updated_at: type(^now, :utc_datetime_usec)
        }

    Repo.insert_all(Assignment, implicit)
  end

  defp orphan(p, generation) do
    Repo.update!(
      Ecto.Changeset.change(p,
        state: "orphaned",
        generation: generation,
        revision: p.revision + 1
      )
    )

    Repo.insert_all("account_profile_events", [
      %{
        id: Ecto.UUID.bingenerate(),
        kind: "orphan",
        payload: %{"profile_id" => p.id, "generation" => generation}
      }
    ])
  end

  defp upsert(profile, key, entry, generation) do
    p = profile || %Profile{key: key, revision: 0}

    p
    |> Ecto.Changeset.change(
      label: entry["label"],
      ownership: entry["ownership"],
      values: entry["values"],
      state: "active",
      generation: generation,
      revision: p.revision + 1
    )
    |> Repo.insert_or_update!()
  end
end
