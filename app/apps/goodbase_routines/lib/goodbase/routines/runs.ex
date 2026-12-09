defmodule GoodBase.Routines.Runs do
  @moduledoc """
  Starts and reads pgflow runs on behalf of an account.

  pgflow does not know about accounts, so each run started for one is recorded
  in `account_flow_runs`. Reading takes the caller's `GoodBase.Accounts.Scope`
  and only finds that account's runs. A run started with no owner belongs to
  no account and no MCP caller can read it.

  A caller is a scope, the context a Jido action receives (run directly, or by
  an agent through a signal), or `nil`. Start flows from your own actions with
  `start_flow/3` and pass the action's `context` through, otherwise the run
  belongs to no account:

      def run(params, context) do
        GoodBase.Routines.Runs.start_flow(MyFlow, %{"id" => params.id}, context)
      end
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.Repo
  alias GoodBase.Routines.AccountRun
  alias PgFlow.Schema.Run

  @type caller :: Scope.t() | map() | nil

  @doc "Starts a flow and, when the caller has an account, records the run as its own."
  @spec start_flow(module(), map(), caller()) :: {:ok, Ecto.UUID.t()} | {:error, term()}
  def start_flow(flow, input, caller) do
    case owner(caller) do
      nil -> PgFlow.start_flow(flow, input)
      owner -> Repo.transact(fn -> start_owned(flow, input, owner) end)
    end
  end

  defp start_owned(flow, input, {account_id, user_id}) do
    with {:ok, run_id} <- PgFlow.start_flow(flow, input) do
      Repo.insert!(%AccountRun{run_id: run_id, account_id: account_id, user_id: user_id})
      {:ok, run_id}
    end
  end

  @doc "The context map handed to a Jido action run for `scope`."
  @spec action_context(Scope.t()) :: %{scope: Scope.t()}
  def action_context(%Scope{} = scope), do: %{scope: scope}

  @doc """
  The id an agent instance runs under. Each account gets its own instance, so
  agent state never crosses accounts.
  """
  @spec agent_instance_id(Scope.t(), String.t()) :: String.t()
  def agent_instance_id(%Scope{account: %Account{id: account_id}}, id),
    do: "account:#{account_id}:#{id}"

  @doc """
  The signal subject that carries the caller into an agent's actions, where
  the context holds the signal instead of the scope.
  """
  @spec signal_subject(caller()) :: String.t() | nil
  def signal_subject(caller) do
    case owner(caller) do
      {account_id, nil} -> "accounts/#{account_id}"
      {account_id, user_id} -> "accounts/#{account_id}/users/#{user_id}"
      nil -> nil
    end
  end

  @doc "Fetches a run with its step states, if it belongs to the scope's account."
  @spec fetch(Scope.t(), String.t()) :: {:ok, Run.t()} | {:error, :not_found}
  def fetch(%Scope{account: %Account{id: account_id}}, run_id) do
    with {:ok, run_id} <- Ecto.UUID.cast(run_id),
         true <- owned?(account_id, run_id),
         {:ok, run} <- PgFlow.Runs.get_with_states(Repo, run_id) do
      {:ok, run}
    else
      _hidden -> {:error, :not_found}
    end
  end

  @doc """
  Lists the scope's account's runs, newest first.

  Options: `:flow_slugs` (required list), `:status` and `:limit`.
  """
  @spec list(Scope.t(), keyword()) :: [map()]
  def list(%Scope{account: %Account{id: account_id}}, opts) do
    Run
    |> join(:inner, [run], owned in AccountRun,
      on: owned.run_id == run.run_id and owned.account_id == ^account_id
    )
    |> where([run], run.flow_slug in ^Keyword.fetch!(opts, :flow_slugs))
    |> filter_status(opts[:status])
    |> order_by([run], desc: run.started_at, desc: run.run_id)
    |> limit(^Keyword.get(opts, :limit, 20))
    |> select(
      [run],
      map(run, [:run_id, :flow_slug, :status, :input, :output, :started_at, :completed_at])
    )
    |> Repo.all()
  end

  defp filter_status(query, nil), do: query
  defp filter_status(query, status), do: where(query, [run], run.status == ^status)

  defp owned?(account_id, run_id) do
    Repo.exists?(
      from owned in AccountRun, where: owned.run_id == ^run_id and owned.account_id == ^account_id
    )
  end

  # {account_id, user_id} for a caller with an account, nil otherwise.
  defp owner(%Scope{account: %Account{id: account_id}} = scope),
    do: {account_id, user_id(scope.user)}

  defp owner(%{scope: %Scope{} = scope}), do: owner(scope)

  defp owner(%{signal: %{subject: "accounts/" <> rest}}) do
    case String.split(rest, "/") do
      [account_id] -> cast_owner(account_id, nil)
      [account_id, "users", user_id] -> cast_owner(account_id, user_id)
      _other -> nil
    end
  end

  defp owner(_caller), do: nil

  defp cast_owner(account_id, user_id) do
    with {:ok, account_id} <- Ecto.UUID.cast(account_id),
         {:ok, user_id} <- cast_optional(user_id) do
      {account_id, user_id}
    else
      :error -> nil
    end
  end

  defp cast_optional(nil), do: {:ok, nil}
  defp cast_optional(id), do: Ecto.UUID.cast(id)

  defp user_id(%User{id: id}), do: id
  defp user_id(_user), do: nil
end
