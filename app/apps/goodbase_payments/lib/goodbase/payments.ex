defmodule GoodBase.Payments do
  @moduledoc """
  Account billing context for `apps/goodbase_payments`.

  Exposes configuration accessors and the authoritative local read helpers
  (`customer_for_account/1`, `live_subscription/1`, and `access?/2`) backed by
  the mirrored `payments_*` tables on `GoodBase.Repo`.
  """

  import Ecto.Query

  alias GoodBase.Payments.{Credits, Customer, Entitlements, Status, Subscription}
  alias GoodBase.Repo

  @doc "Returns the `config :goodbase_payments, GoodBase.Payments` keyword list."
  @spec config() :: keyword()
  def config, do: Application.get_env(:goodbase_payments, __MODULE__, [])

  @doc "Returns the configured `GoodBase.Payments.Provider` module."
  @spec provider() :: module()
  def provider do
    Keyword.get(config(), :provider, GoodBase.Payments.Stripe.Provider)
  end

  @doc "Returns the configured `past_due` grace window in days (default `7`)."
  @spec past_due_grace_days() :: non_neg_integer()
  def past_due_grace_days do
    Keyword.get(config(), :past_due_grace_days, 7)
  end

  @doc "Returns the configured checkout options keyword list."
  @spec checkout_config() :: keyword()
  def checkout_config do
    Keyword.get(config(), :checkout, [])
  end

  @doc "Returns the mirrored `Customer` record for `account_id`, or `nil`."
  @spec customer_for_account(String.t()) :: Customer.t() | nil
  def customer_for_account(account_id) when is_binary(account_id) do
    Repo.get_by(Customer, account_id: account_id)
  end

  @doc """
  Returns the account's live `Subscription` (status not in `[:ended, :incomplete]`)
  with `:items` preloaded, or `nil`.
  """
  @spec live_subscription(String.t()) :: Subscription.t() | nil
  def live_subscription(account_id) when is_binary(account_id) do
    from(s in Subscription,
      where: s.account_id == ^account_id and s.status not in [:ended, :incomplete],
      preload: [:items],
      limit: 1
    )
    |> Repo.one()
  end

  @doc """
  Returns `true` if `account_id` currently has a mirrored subscription that
  grants paid-plan access at `now` (default `DateTime.utc_now/0`).
  """
  @spec access?(String.t(), DateTime.t()) :: boolean()
  def access?(account_id, now \\ DateTime.utc_now()) when is_binary(account_id) do
    account_id
    |> live_subscription()
    |> Status.access?(now)
  end

  @doc "Returns the account's effective plan key (paid plan when active, else free plan or `nil`)."
  @spec plan_key(String.t(), keyword()) :: String.t() | nil
  defdelegate plan_key(account_id, opts \\ []), to: Entitlements

  @doc "Checks whether `account_id` satisfies `:active`, `{:plan, key}`, or `[plans: keys]`."
  @spec entitled?(String.t(), :active | {:plan, String.t() | atom()} | keyword(), keyword()) ::
          boolean()
  defdelegate entitled?(account_id, requirement, opts \\ []), to: Entitlements

  @doc "Returns the current prepaid credit balance for `account_id` (`0` if never funded)."
  @spec credit_balance(String.t()) :: integer()
  defdelegate credit_balance(account_id), to: Credits, as: :balance

  @doc "Consumes prepaid credits for `account_id`, idempotently keyed by `idempotency_key`."
  @spec consume_credits(String.t(), pos_integer(), String.t(), keyword()) ::
          {:ok, Credits.ledger_result()} | {:error, term()}
  defdelegate consume_credits(account_id, amount, idempotency_key, opts \\ []),
    to: Credits,
    as: :consume
end
