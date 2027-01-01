defmodule GoodBase.Runtime.Production.Access.Approvals do
  @moduledoc """
  Lets a superadmin's OAuth login read one recorded account for an hour.

  A login is one OAuth grant. Only a superadmin can approve or revoke, and only
  a superadmin's login can be approved, including the approver's own. Each
  change commits together with its ledger entry, or not at all. Reads look the
  approval up every time, so a change needs no restart.
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Access.Principal
  alias GoodBase.Runtime.Production.{Audit, Fields, Policy, Release}
  alias GoodBase.Runtime.Production.Storage.Approval

  @seconds 3_600
  @db [log: false, telemetry_event: nil]

  @type error ::
          :disabled
          | :forbidden
          | :not_recorded
          | :not_superadmin_login
          | :not_found
          | :audit_unavailable
          | :store_unavailable

  @doc "Approve a login for one account. Approving it again starts a new hour."
  @spec approve(Scope.t(), binary(), binary()) :: {:ok, struct()} | {:error, error()}
  def approve(scope, grant_id, account_id) do
    change(scope, grant_id, account_id, :login_approved, fn policy, approver ->
      with {:ok, _} <- recorded(policy, account_id),
           {:ok, _} <- login(grant_id) do
        now = DateTime.utc_now(:second)
        Repo.delete_all(from(a in Approval, where: a.expires_at <= ^now), @db)

        row = %Approval{
          grant_id: grant_id,
          account_id: account_id,
          approved_by: approver.id,
          approved_at: now,
          expires_at: DateTime.add(now, @seconds)
        }

        Repo.insert(
          row,
          [on_conflict: :replace_all, conflict_target: [:grant_id, :account_id]] ++ @db
        )
      end
    end)
  end

  @doc "End a login's access to one account, including reads already in progress."
  @spec revoke(Scope.t(), binary(), binary()) :: {:ok, struct()} | {:error, error()}
  def revoke(scope, grant_id, account_id) do
    change(scope, grant_id, account_id, :login_revoked, fn _, _ ->
      query =
        from(a in Approval,
          where: a.grant_id == ^grant_id and a.account_id == ^account_id,
          select: a
        )

      case Repo.delete_all(query, @db) do
        {1, [row]} -> {:ok, row}
        {0, _} -> {:error, :not_found}
      end
    end)
  end

  defp change(scope, grant_id, account_id, event, write) do
    with {:ok, policy} <- policy(),
         true <- Fields.uuid?(grant_id) and Fields.uuid?(account_id) do
      Repo.transact(fn -> recorded_change(scope, policy, event, write) end)
    else
      false -> {:error, :not_found}
      error -> error
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :store_unavailable}
  end

  defp recorded_change(scope, policy, event, write) do
    with {:ok, approver} <- superadmin(scope),
         {:ok, row} <- write.(policy, approver),
         :ok <- Audit.login(event, Policy.pin(policy), row, approver.id) do
      {:ok, row}
    end
  end

  # The policy this node booted with. It only says which accounts are recorded;
  # who may change an approval is checked on every call.
  defp policy do
    case Release.active() do
      {:ok, _} = ok -> ok
      :error -> {:error, :disabled}
    end
  end

  defp superadmin(%Scope{admin_api_key: nil, user: %User{id: id}} = scope) do
    with true <- Scope.superadmin?(scope),
         %User{superadmin: true, confirmed_at: %NaiveDateTime{}} = user <- Repo.get(User, id, @db) do
      {:ok, user}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp superadmin(_), do: {:error, :forbidden}

  defp recorded(policy, account_id) do
    with {:ok, _} <- Policy.account(policy, Policy.pin(policy), account_id),
         %Account{status: :active} = account <- Repo.get(Account, account_id, @db) do
      {:ok, account}
    else
      _ -> {:error, :not_recorded}
    end
  end

  defp login(grant_id) do
    case Principal.login(grant_id) do
      {:ok, %User{superadmin: true} = user, _} -> {:ok, user}
      {:error, :unavailable} -> {:error, :store_unavailable}
      _ -> {:error, :not_superadmin_login}
    end
  end
end
