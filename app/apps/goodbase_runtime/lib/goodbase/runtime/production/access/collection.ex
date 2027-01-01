defmodule GoodBase.Runtime.Production.Access.Collection do
  @moduledoc "Account and generation checks shared by passive leases and system captures."

  import Ecto.Query, only: [from: 2]

  alias GoodBase.Accounts
  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.{Policy, TenantGrant}

  @type sources :: %{
          required(:pin) => (-> Policy.pin()),
          required(:ledger_ready) => (-> :ok | {:error, term()}),
          optional(:account) => (binary() -> Account.t() | nil),
          optional(:inactive) => (-> [binary()])
        }

  @doc "Requires a fresh active tenant, matching pin and writable local ledger."
  @spec check(Policy.t(), binary(), sources()) :: {:ok, Policy.pin()} | {:error, :forbidden}
  def check(policy, id, sources) do
    account = Map.get(sources, :account, &Accounts.get_account/1)

    with active <- sources.pin.(),
         {:ok, _} <- Policy.account(policy, active, id),
         %Account{id: ^id, status: :active} <- account.(id),
         :ok <- sources.ledger_ready.() do
      {:ok, active}
    else
      _ -> {:error, :forbidden}
    end
  catch
    _, _ -> {:error, :forbidden}
  end

  @doc """
  Check the pin and the ledger for every account at once, and return the IDs of
  accounts that are not active. Distinguish temporary store failures from
  definitive revocation.
  """
  @spec renew(Policy.t(), sources()) ::
          {:ok, [binary()]} | {:error, :forbidden | :store_unavailable}
  def renew(policy, sources) do
    with true <- sources.pin.() === Policy.pin(policy),
         inactive when is_list(inactive) <- Map.get(sources, :inactive, &inactive/0).(),
         :ok <- sources.ledger_ready.() do
      {:ok, inactive}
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

  # The partial index accounts_inactive_index holds only these rows.
  defp inactive do
    Repo.all(from(a in Account, where: a.status != :active, select: a.id),
      log: false,
      telemetry_event: nil
    )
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
