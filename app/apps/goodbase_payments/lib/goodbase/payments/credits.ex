defmodule GoodBase.Payments.Credits do
  @moduledoc """
  Prepaid credit ledger for accounts (`payments_credit_balances` and
  `payments_credit_transactions`).

  Every balance change runs inside a database transaction with a row-level
  `FOR UPDATE` lock on the account's balance row and records an immutable ledger
  entry keyed by `(account_id, idempotency_key)`. Duplicate replays return the
  original transaction without double-granting or double-deducting credits.
  """

  import Ecto.Query

  alias GoodBase.Accounts.Account
  alias GoodBase.Payments

  alias GoodBase.Payments.{
    Audit,
    Catalog,
    CreditBalance,
    CreditTransaction,
    Notifications,
    Order
  }

  alias GoodBase.Repo

  @default_tx_limit 25
  @grant_kinds [:grant, :purchase, :bonus, :adjustment]
  @adjust_kinds [:adjustment, :refund, :expire]

  @type ledger_result :: %{
          balance: integer(),
          transaction: CreditTransaction.t(),
          idempotent?: boolean()
        }

  @doc "Returns the current prepaid credit balance for `account_id` (`0` if never funded)."
  @spec balance(String.t()) :: integer()
  def balance(account_id) when is_binary(account_id) do
    from(b in CreditBalance, where: b.account_id == ^account_id, select: b.balance)
    |> Repo.one() || 0
  end

  @doc """
  Returns a read-only credit summary for `account_id`, including current
  balance, lifetime totals, low-balance warning flag, and recent transactions.
  """
  @spec summary(String.t(), keyword()) :: map()
  def summary(account_id, opts \\ []) when is_binary(account_id) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    limit = Keyword.get(opts, :limit, @default_tx_limit)
    offset = Keyword.get(opts, :offset, 0)
    threshold = Catalog.low_credit_threshold(config)

    bal = Repo.get_by(CreditBalance, account_id: account_id)
    current = if bal, do: bal.balance, else: 0
    transactions = list_transactions(account_id, limit: limit, offset: offset)

    %{
      balance: current,
      lifetime_granted: if(bal, do: bal.lifetime_granted, else: 0),
      lifetime_consumed: if(bal, do: bal.lifetime_consumed, else: 0),
      low_balance_threshold: threshold,
      low_balance?: low_balance?(bal, current, threshold),
      transactions: transactions
    }
  end

  @doc "Lists immutable credit transactions for `account_id`, newest first."
  @spec list_transactions(String.t(), keyword()) :: [CreditTransaction.t()]
  def list_transactions(account_id, opts \\ []) when is_binary(account_id) do
    limit = Keyword.get(opts, :limit, @default_tx_limit)
    offset = Keyword.get(opts, :offset, 0)
    kind = Keyword.get(opts, :kind)

    query =
      from(t in CreditTransaction,
        where: t.account_id == ^account_id,
        order_by: [desc: t.inserted_at, desc: t.id],
        limit: ^limit,
        offset: ^offset
      )

    query = if kind, do: from(t in query, where: t.kind == ^kind), else: query
    Repo.all(query)
  end

  @doc """
  Consumes `amount` prepaid credits from `account_id`, idempotent per
  `(account_id, idempotency_key)`.

  Returns `{:error, :insufficient_credits}` if the balance is below `amount`.
  When the balance crosses below the configured `:credits`
  `:low_balance_threshold`, notifies members with `billing:view`.
  """
  @spec consume(String.t(), pos_integer(), String.t(), keyword()) ::
          {:ok, ledger_result()} | {:error, term()}
  def consume(account_id, amount, idempotency_key, opts \\ [])

  def consume(account_id, amount, idempotency_key, opts)
      when is_binary(account_id) and is_integer(amount) and amount > 0 and
             is_binary(idempotency_key) and idempotency_key != "" do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)

    Repo.transaction(fn ->
      bal = lock_balance!(account_id)

      case find_transaction(account_id, idempotency_key) do
        %CreditTransaction{} = existing ->
          %{balance: bal.balance, transaction: existing, idempotent?: true}

        nil ->
          apply_consume!(bal, amount, idempotency_key, config, opts)
      end
    end)
  end

  def consume(_account_id, _amount, _idempotency_key, _opts), do: {:error, :invalid_arguments}

  @doc """
  Grants `amount` positive prepaid credits to `account_id`, idempotent per
  `(account_id, idempotency_key)`.

  Options:
  - `:kind` — one of `[:grant, :purchase, :bonus, :adjustment]` (default `:grant`)
  - `:order_id` — linked `payments_orders` ID
  - `:description` — human-readable ledger note
  - `:metadata` — extra map stored on the transaction
  - `:actor` — audit actor (`Scope.t()` or system tuple; defaults to `{:system, "payments", account_id}`)
  - `:audit?` — whether to write an audit log entry (default `true`)
  """
  @spec grant(String.t(), pos_integer(), String.t(), keyword()) ::
          {:ok, ledger_result()} | {:error, term()}
  def grant(account_id, amount, idempotency_key, opts \\ [])

  def grant(account_id, amount, idempotency_key, opts)
      when is_binary(account_id) and is_integer(amount) and amount > 0 and
             is_binary(idempotency_key) and idempotency_key != "" do
    kind = Keyword.get(opts, :kind, :grant)

    if kind in @grant_kinds do
      run_grant_tx(account_id, amount, kind, idempotency_key, opts)
    else
      {:error, :invalid_kind}
    end
  end

  def grant(_account_id, _amount, _idempotency_key, _opts), do: {:error, :invalid_arguments}

  @doc """
  Applies a signed non-zero credit adjustment (`:adjustment`, `:refund`, or
  `:expire`) to `account_id`, idempotent per `(account_id, idempotency_key)`.

  Unlike `consume/4`, adjustments may drive the balance negative (for example,
  refunding or disputing a credit pack after credits were already spent) so the
  ledger invariant `balance == SUM(transactions.amount)` is preserved.
  """
  @spec adjust(String.t(), integer(), String.t(), keyword()) ::
          {:ok, ledger_result()} | {:error, term()}
  def adjust(account_id, delta, idempotency_key, opts \\ [])

  def adjust(account_id, delta, idempotency_key, opts)
      when is_binary(account_id) and is_integer(delta) and delta != 0 and
             is_binary(idempotency_key) and idempotency_key != "" do
    kind = Keyword.get(opts, :kind, :adjustment)

    if kind in @adjust_kinds do
      run_adjust_tx(account_id, delta, kind, idempotency_key, opts)
    else
      {:error, :invalid_kind}
    end
  end

  def adjust(_account_id, _delta, _idempotency_key, _opts), do: {:error, :invalid_arguments}

  @doc """
  Grants base and optional bonus credits for a paid `Order` and its
  `Catalog.Product`, idempotently keyed by `order.id`.
  """
  @spec grant_for_order(Order.t(), Catalog.Product.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def grant_for_order(order, product, opts \\ [])

  def grant_for_order(%Order{}, %Catalog.Product{credits: nil}, _opts), do: {:ok, 0}

  def grant_for_order(%Order{} = order, %Catalog.Product{} = product, opts) do
    base_credits = Keyword.get(opts, :base_credits, product.credits * order.quantity)

    bonus_credits =
      Keyword.get(opts, :bonus_credits, (product.bonus_credits || 0) * order.quantity)

    actor = Keyword.get(opts, :actor, Audit.stripe_actor(order.account_id))

    base_opts = [
      kind: :purchase,
      order_id: order.id,
      actor: actor,
      description: "Purchased #{product.name}",
      metadata: %{"product_key" => product.key, "quantity" => order.quantity}
    ]

    with {:ok, _} <-
           grant(order.account_id, base_credits, "order:#{order.id}:purchase", base_opts),
         :ok <- maybe_grant_bonus(order, product, bonus_credits, actor) do
      {:ok, granted_for_order(order.id)}
    end
  end

  defp granted_for_order(order_id) do
    from(t in CreditTransaction,
      where: t.order_id == ^order_id and t.kind in [:purchase, :bonus],
      select: coalesce(sum(t.amount), 0)
    )
    |> Repo.one()
    |> to_integer()
  end

  @doc """
  Claws back credits granted by `order` up to `target_clawback` total units,
  subtracting any prior `:refund` entries for that order so partial and full
  refunds or lost disputes never over-reverse credits.
  """
  @spec clawback_for_order(Order.t(), non_neg_integer(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def clawback_for_order(order, target_clawback, idempotency_key, opts \\ [])

  def clawback_for_order(%Order{credits_granted: 0}, _target, _key, _opts), do: {:ok, 0}

  def clawback_for_order(%Order{} = order, target_clawback, idempotency_key, opts)
      when is_integer(target_clawback) and target_clawback >= 0 and is_binary(idempotency_key) do
    capped_target = min(target_clawback, order.credits_granted)

    Repo.transaction(fn ->
      _bal = lock_balance!(order.account_id)
      delta = max(capped_target - already_clawed_back(order.id), 0)
      apply_clawback!(order, delta, idempotency_key, opts)
    end)
  end

  defp run_grant_tx(account_id, amount, kind, idempotency_key, opts) do
    Repo.transaction(fn ->
      bal = lock_balance!(account_id)

      case find_transaction(account_id, idempotency_key) do
        %CreditTransaction{} = existing ->
          %{balance: bal.balance, transaction: existing, idempotent?: true}

        nil ->
          apply_grant!(bal, amount, kind, idempotency_key, opts)
      end
    end)
  end

  defp run_adjust_tx(account_id, delta, kind, idempotency_key, opts) do
    Repo.transaction(fn ->
      bal = lock_balance!(account_id)

      case find_transaction(account_id, idempotency_key) do
        %CreditTransaction{} = existing ->
          %{balance: bal.balance, transaction: existing, idempotent?: true}

        nil ->
          apply_adjustment!(bal, delta, kind, idempotency_key, opts)
      end
    end)
  end

  defp apply_clawback!(_order, 0, _idempotency_key, _opts), do: 0

  defp apply_clawback!(order, delta, idempotency_key, opts) do
    adjust_opts =
      Keyword.merge(
        [
          kind: :refund,
          order_id: order.id,
          actor: Audit.stripe_actor(order.account_id),
          description: "Refund clawback for #{order.product_key}",
          metadata: %{"product_key" => order.product_key}
        ],
        opts
      )

    case adjust(order.account_id, -delta, idempotency_key, adjust_opts) do
      {:ok, _} -> delta
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp apply_consume!(bal, amount, idempotency_key, config, opts) do
    if bal.balance < amount do
      Repo.rollback(:insufficient_credits)
    end

    new_balance = bal.balance - amount

    {:ok, _updated} =
      bal
      |> CreditBalance.changeset(%{
        balance: new_balance,
        lifetime_consumed: bal.lifetime_consumed + amount
      })
      |> Repo.update()

    tx =
      insert_transaction!(%{
        account_id: bal.account_id,
        order_id: Keyword.get(opts, :order_id),
        kind: :consume,
        amount: -amount,
        balance_after: new_balance,
        idempotency_key: idempotency_key,
        description: Keyword.get(opts, :description),
        metadata: Keyword.get(opts, :metadata, %{})
      })

    maybe_notify_low_balance(bal.account_id, bal.balance, new_balance, config)
    %{balance: new_balance, transaction: tx, idempotent?: false}
  end

  defp apply_grant!(bal, amount, kind, idempotency_key, opts) do
    new_balance = bal.balance + amount

    {:ok, _updated} =
      bal
      |> CreditBalance.changeset(%{
        balance: new_balance,
        lifetime_granted: bal.lifetime_granted + amount
      })
      |> Repo.update()

    tx =
      insert_transaction!(%{
        account_id: bal.account_id,
        order_id: Keyword.get(opts, :order_id),
        kind: kind,
        amount: amount,
        balance_after: new_balance,
        idempotency_key: idempotency_key,
        description: Keyword.get(opts, :description),
        metadata: Keyword.get(opts, :metadata, %{})
      })

    if Keyword.get(opts, :audit?, true) do
      actor = Keyword.get(opts, :actor, {:system, "payments", bal.account_id})

      Audit.credits_granted(actor, tx.id, %{
        kind: kind,
        amount: amount,
        balance_after: new_balance,
        idempotency_key: idempotency_key
      })
    end

    %{balance: new_balance, transaction: tx, idempotent?: false}
  end

  defp apply_adjustment!(bal, delta, kind, idempotency_key, opts) do
    new_balance = bal.balance + delta
    granted_inc = if delta > 0, do: delta, else: 0

    {:ok, _updated} =
      bal
      |> CreditBalance.changeset(%{
        balance: new_balance,
        lifetime_granted: bal.lifetime_granted + granted_inc
      })
      |> Repo.update()

    tx =
      insert_transaction!(%{
        account_id: bal.account_id,
        order_id: Keyword.get(opts, :order_id),
        kind: kind,
        amount: delta,
        balance_after: new_balance,
        idempotency_key: idempotency_key,
        description: Keyword.get(opts, :description),
        metadata: Keyword.get(opts, :metadata, %{})
      })

    if Keyword.get(opts, :audit?, true) do
      actor = Keyword.get(opts, :actor, {:system, "payments", bal.account_id})

      Audit.credits_adjusted(actor, tx.id, %{
        kind: kind,
        amount: delta,
        balance_after: new_balance,
        idempotency_key: idempotency_key
      })
    end

    %{balance: new_balance, transaction: tx, idempotent?: false}
  end

  defp maybe_grant_bonus(_order, _product, 0, _actor), do: :ok

  defp maybe_grant_bonus(order, product, bonus_credits, actor) do
    bonus_opts = [
      kind: :bonus,
      order_id: order.id,
      actor: actor,
      description: "Bonus credits for #{product.name}",
      metadata: %{"product_key" => product.key, "quantity" => order.quantity}
    ]

    case grant(order.account_id, bonus_credits, "order:#{order.id}:bonus", bonus_opts) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp maybe_notify_low_balance(account_id, old_balance, new_balance, config) do
    threshold = Catalog.low_credit_threshold(config)

    if is_integer(threshold) and old_balance >= threshold and new_balance < threshold do
      account = Repo.get(Account, account_id)

      params = %{
        "account_name" => (account && account.name) || "your account",
        "balance" => new_balance,
        "threshold" => threshold,
        "billing_url" => billing_url(account)
      }

      Notifications.notify_account(account_id, "payments:low_credits", params)
    end

    :ok
  end

  defp billing_url(%Account{slug: slug}) when is_binary(slug) do
    GoodBaseWeb.Endpoint.url() <> "/dashboard/accounts/#{slug}/billing"
  end

  defp billing_url(_), do: nil

  defp low_balance?(nil, _current, _threshold), do: false

  defp low_balance?(%CreditBalance{lifetime_granted: granted}, current, threshold)
       when is_integer(threshold) and granted > 0 do
    current < threshold
  end

  defp low_balance?(_bal, _current, _threshold), do: false

  defp lock_balance!(account_id) do
    %CreditBalance{}
    |> CreditBalance.changeset(%{
      account_id: account_id,
      balance: 0,
      lifetime_granted: 0,
      lifetime_consumed: 0
    })
    |> Repo.insert(on_conflict: :nothing, conflict_target: [:account_id])

    from(b in CreditBalance, where: b.account_id == ^account_id, lock: "FOR UPDATE")
    |> Repo.one!()
  end

  defp find_transaction(account_id, idempotency_key) do
    Repo.get_by(CreditTransaction, account_id: account_id, idempotency_key: idempotency_key)
  end

  defp already_clawed_back(order_id) do
    from(t in CreditTransaction,
      where: t.order_id == ^order_id and t.kind == :refund,
      select: coalesce(sum(-t.amount), 0)
    )
    |> Repo.one()
    |> to_integer()
  end

  defp to_integer(nil), do: 0
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)

  defp insert_transaction!(attrs) do
    case %CreditTransaction{} |> CreditTransaction.changeset(attrs) |> Repo.insert() do
      {:ok, tx} -> tx
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end
end
