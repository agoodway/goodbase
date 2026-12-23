defmodule GoodBase.Payments.Customers do
  @moduledoc """
  Lazy billing customer provisioning for GoodBase accounts.

  Creates at most one Stripe customer per account (tagged with
  `metadata.account_id`) and mirrors it into `payments_customers`.
  """

  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.Payments
  alias GoodBase.Payments.{Audit, Customer}
  alias GoodBase.Repo

  @doc """
  Returns the account's mirrored `Customer`, creating one in Stripe on first use.

  Concurrent calls for the same account share the deterministic
  `Idempotency-Key` (`"customer:<account_id>"`) and reconcile on the unique
  `account_id` constraint.
  """
  @spec ensure_customer(Scope.t(), keyword()) :: {:ok, Customer.t()} | {:error, term()}
  def ensure_customer(%Scope{account: %Account{} = account, user: user} = scope, opts \\ []) do
    case Payments.customer_for_account(account.id) do
      %Customer{deleted_at: nil} = customer ->
        {:ok, customer}

      _missing_or_deleted ->
        create_and_mirror(scope, account, user, opts)
    end
  end

  defp create_and_mirror(scope, account, user, opts) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)

    params =
      %{
        name: account.name,
        email: user && user.email,
        metadata: %{account_id: account.id, account_slug: account.slug}
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    req_opts =
      opts
      |> Keyword.take([:secret_key, :api_version, :base_url, :req_options])
      |> Keyword.put(:idempotency_key, "customer:#{account.id}")

    with {:ok, raw} <- provider.create_customer(params, req_opts) do
      upsert_mirrored_customer(scope, account, raw)
    end
  end

  defp upsert_mirrored_customer(scope, account, %{"id" => provider_customer_id} = raw) do
    attrs = %{
      account_id: account.id,
      provider: "stripe",
      provider_customer_id: provider_customer_id,
      livemode: raw["livemode"] == true,
      email: raw["email"],
      name: raw["name"],
      currency: raw["currency"],
      deleted_at: nil
    }

    case Payments.customer_for_account(account.id) do
      nil ->
        insert_or_reload_customer(scope, account.id, provider_customer_id, attrs)

      %Customer{} = existing ->
        existing |> Customer.changeset(attrs) |> Repo.update()
    end
  end

  defp insert_or_reload_customer(scope, account_id, provider_customer_id, attrs) do
    changeset = Customer.changeset(%Customer{}, attrs)

    case Repo.insert(changeset, on_conflict: :nothing, conflict_target: [:account_id]) do
      {:ok, %Customer{id: id} = customer} when is_binary(id) ->
        Audit.customer_created(scope, customer.id, %{
          provider_customer_id: provider_customer_id
        })

        {:ok, customer}

      {:ok, _conflict_noop} ->
        case Payments.customer_for_account(account_id) do
          %Customer{} = winner -> {:ok, winner}
          nil -> {:error, :customer_conflict}
        end

      {:error, changeset} ->
        {:error, changeset}
    end
  end
end
