defmodule GoodBase.AccountProfiles.History do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.AccountProfiles.Changes
  alias GoodBase.{Audit, Repo}

  @doc "Strip persistence metadata or wrap a bulk count for transport."
  def plain(n) when is_integer(n), do: %{count: n}
  def plain(row), do: row |> Map.from_struct() |> Map.delete(:__meta__)

  @doc "Write the audit entry and outbox event in the policy transaction."
  def record(scope, cmd, result, state) do
    event =
      %{
        "action" => cmd.action,
        "actor_id" => scope.user.id,
        "command" => Map.from_struct(cmd),
        "result" => result,
        "previous" => state.previous
      }
      |> Jason.encode!()
      |> Jason.decode!()

    id = Ecto.UUID.generate()
    account_id = if cmd.account_id, do: Ecto.UUID.dump!(cmd.account_id)

    Repo.insert_all("account_profile_events", [
      %{id: Ecto.UUID.dump!(id), kind: "change", account_id: account_id, payload: event}
    ])

    case cmd.action do
      "delete" ->
        assignment_events(Enum.map(state.rows, &elem(&1, 0)), cmd.replacement_id)

      "clear_assignment" ->
        assignment_events(Changes.ids(cmd), nil)

      action when action in ~w(assign bulk_assign) ->
        assignment_events(Changes.ids(cmd), cmd.profile_id)

      _ ->
        :ok
    end

    Audit.log(
      scope,
      "account_profile." <> cmd.action,
      {"account_profile", cmd.profile_id || cmd.account_id || id},
      metadata: event
    )

    {:ok, result}
  end

  defp assignment_events(ids, profile_id) do
    ids
    |> Enum.chunk_every(500)
    |> Enum.each(fn batch ->
      accounts = Enum.map(batch, &Ecto.UUID.dump!/1)

      pending =
        from e in "account_profile_events",
          where: e.kind == "assignment" and e.account_id in ^accounts and is_nil(e.processed_at)

      Repo.update_all(pending, set: [processed_at: DateTime.utc_now()])

      events =
        Enum.map(
          accounts,
          &%{
            id: Ecto.UUID.bingenerate(),
            account_id: &1,
            kind: "assignment",
            payload: %{"profile_id" => profile_id}
          }
        )

      Repo.insert_all("account_profile_events", events)
    end)
  end

  @doc "Operator history in reverse chronological order."
  def entries,
    do:
      from(e in "account_profile_events",
        where: e.kind == "change",
        order_by: [desc: e.inserted_at, desc: e.id],
        select: %{payload: e.payload, inserted_at: e.inserted_at}
      )
end
