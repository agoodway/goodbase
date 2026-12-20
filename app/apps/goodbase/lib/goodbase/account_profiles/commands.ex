defmodule GoodBase.AccountProfiles.Commands do
  @moduledoc "Preview changes inside a rolled-back savepoint. Applying repeats the same evaluation under the policy writer lock."
  alias GoodBase.AccountProfiles.{Changes, Command, History, Preview, Store}
  alias GoodBase.{FeatureFlags, Repo}
  alias GoodBase.Spending.Ledger

  @doc "Evaluate the proposed command and roll back the speculative writes."
  def preview(scope, cmd), do: run(scope, cmd, :preview)

  @doc "Apply a command only if its preview token still matches."
  def apply_change(scope, cmd, token) when is_binary(token), do: run(scope, cmd, token)
  def apply_change(_, _, _), do: {:error, :stale_preview}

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
