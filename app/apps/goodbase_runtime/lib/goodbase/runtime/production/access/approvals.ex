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
  alias GoodBase.Oauth.GrantLifecycle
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

  @type login :: %{
          grant_id: binary(),
          email: String.t(),
          client: String.t(),
          signed_in_at: DateTime.t(),
          approvals: [
            %{
              grant_id: binary(),
              account_id: binary(),
              account: String.t(),
              approved_by: String.t() | nil,
              expires_at: DateTime.t()
            }
          ]
        }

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

  @doc """
  Every login that can be approved, newest first, with the accounts it may
  read now. Only a superadmin's live `api:read` logins appear.
  """
  @spec logins(Scope.t()) :: {:ok, [login()]} | {:error, error()}
  def logins(scope) do
    guarded(scope, fn ->
      approvals = Enum.group_by(current(), & &1.grant_id)

      for id <- Repo.all(from(u in User, where: u.superadmin, select: u.id), @db),
          login <- Repo.all(live(id), @db) do
        Map.put(login, :approvals, Map.get(approvals, login.grant_id, []))
      end
      |> Enum.sort_by(& &1.signed_in_at, {:desc, DateTime})
    end)
  end

  defp live(user_id) do
    from([_, g, c, u] in GrantLifecycle.live_pairs(user_id),
      where: g.scopes == ^["api:read"],
      distinct: g.id,
      select: %{grant_id: g.id, email: u.email, client: c.name, signed_in_at: g.inserted_at}
    )
  end

  defp current do
    Repo.all(
      from(a in Approval,
        join: account in Account,
        on: account.id == a.account_id,
        left_join: by in User,
        on: by.id == a.approved_by,
        where: a.expires_at > ^DateTime.utc_now(:second),
        order_by: account.name,
        select: %{
          grant_id: a.grant_id,
          account_id: account.id,
          account: account.name,
          approved_by: by.email,
          expires_at: a.expires_at
        }
      ),
      @db
    )
  end

  @doc "Up to 20 active recorded accounts whose name or slug contains the text."
  @spec accounts(Scope.t(), String.t()) :: {:ok, [Account.t()]} | {:error, error()}
  def accounts(scope, text) do
    guarded(scope, fn ->
      with {:ok, policy} <- policy() do
        Repo.all(
          from(a in recorded_accounts(policy),
            where:
              fragment("position(lower(?) in lower(?)) > 0", ^text, a.name) or
                fragment("position(lower(?) in lower(?)) > 0", ^text, a.slug),
            order_by: [a.name, a.id],
            limit: 20
          ),
          @db
        )
      end
    end)
  end

  @doc "The active recorded account with this slug."
  @spec account(Scope.t(), String.t()) :: {:ok, Account.t()} | {:error, error()}
  def account(scope, slug) do
    guarded(scope, fn ->
      with {:ok, policy} <- policy() do
        Repo.one(from(a in recorded_accounts(policy), where: a.slug == ^slug), @db) ||
          {:error, :not_recorded}
      end
    end)
  end

  defp recorded_accounts(policy) do
    active = from(a in Account, where: a.status == :active)

    case Policy.settings(policy) do
      [{:all, _}] -> active
      listed -> where(active, [a], a.id in ^Enum.map(listed, &elem(&1, 0)))
    end
  end

  defp guarded(scope, read) do
    with {:ok, _} <- superadmin(scope) do
      case read.() do
        {:error, _} = error -> error
        value -> {:ok, value}
      end
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :store_unavailable}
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
