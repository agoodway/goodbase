defmodule GoodBase.Runtime.Production.Access.Collection do
  @moduledoc "Account and generation checks shared by passive leases and system captures."

  alias GoodBase.Accounts
  alias GoodBase.Accounts.Account
  alias GoodBase.Runtime.Production.{Policy, TenantGrant}

  @type sources :: %{
          required(:pin) => (-> Policy.pin()),
          required(:ledger_ready) => (-> :ok | {:error, term()}),
          optional(:account) => (binary() -> Account.t() | nil)
        }

  @doc "Requires a fresh active tenant, matching pin and writable local ledger."
  @spec check(Policy.t(), binary(), sources()) :: {:ok, Policy.pin()} | {:error, :forbidden}
  def check(policy, id, sources) do
    case probe(policy, id, sources) do
      {:ok, _} = ok -> ok
      _ -> {:error, :forbidden}
    end
  end

  @doc "Distinguish temporary store failures from definitive revocation on renewal."
  @spec probe(Policy.t(), binary(), sources()) ::
          {:ok, Policy.pin()} | {:error, :forbidden | :store_unavailable}
  def probe(policy, id, sources) do
    account = Map.get(sources, :account, &Accounts.get_account/1)

    with active <- sources.pin.(),
         {:ok, _} <- Policy.account(policy, active, id),
         %Account{id: ^id, status: :active} <- account.(id),
         :ok <- sources.ledger_ready.() do
      {:ok, active}
    else
      {:error, :audit_unavailable} -> {:error, :store_unavailable}
      _ -> {:error, :forbidden}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :store_unavailable}
  catch
    :exit, {:timeout, _} -> {:error, :store_unavailable}
    _, _ -> {:error, :forbidden}
  end

  @doc """
  Resolve at reservation, seal and attachment inside the caller's transaction.
  Require the same grant each time and commit the ledger with the transition.
  """
  @spec capture(Policy.t(), TenantGrant.trigger(), sources()) ::
          {:ok, TenantGrant.grant()} | {:error, :forbidden}
  def capture(policy, %{account_id: id} = trigger, sources) do
    with {:ok, active} <- check(policy, id, sources) do
      TenantGrant.capture(policy, active, trigger, %{account_id: id, active: true})
    end
  end

  def capture(_, _, _), do: {:error, :forbidden}
end
