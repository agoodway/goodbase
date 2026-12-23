defmodule GoodBase.Payments.Dunning do
  @moduledoc """
  Failed-payment recovery helpers.

  When a customer attaches a new payment method or changes their default payment
  method in the Stripe Customer Portal, `retry_open_invoices/3` immediately pays
  any mirrored `open` invoices via `POST /v1/invoices/:id/pay` using a
  deterministic `Idempotency-Key` scoped to the invoice and payment method.
  """

  import Ecto.Query

  require Logger

  alias GoodBase.Payments
  alias GoodBase.Payments.{Audit, Invoice, Sync}
  alias GoodBase.Repo

  @doc """
  Retries every mirrored `open` invoice for `account_id` using `payment_method_id`
  as part of the Stripe idempotency key.

  Transient provider errors (`429`, `5xx`, transport failures) halt and return
  `{:error, reason}` so the webhook job retries with backoff. Permanent declines
  (such as a declined card) are logged and skipped without failing the customer
  sync event.
  """
  @spec retry_open_invoices(String.t(), String.t(), keyword()) ::
          {:ok, %{paid: non_neg_integer(), skipped: non_neg_integer()}} | {:error, term()}
  def retry_open_invoices(account_id, payment_method_id, opts \\ [])
      when is_binary(account_id) and is_binary(payment_method_id) and payment_method_id != "" do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    invoices = open_invoices(account_id)

    Enum.reduce_while(invoices, {:ok, %{paid: 0, skipped: 0}}, fn invoice, {:ok, acc} ->
      case pay_one_invoice(provider, invoice, payment_method_id, opts) do
        {:ok, :paid} -> {:cont, {:ok, %{acc | paid: acc.paid + 1}}}
        {:ok, :skipped} -> {:cont, {:ok, %{acc | skipped: acc.skipped + 1}}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp pay_one_invoice(provider, invoice, payment_method_id, opts) do
    req_opts =
      opts
      |> Keyword.take([:secret_key, :api_version, :base_url, :req_options, :context])
      |> Keyword.put(
        :idempotency_key,
        "pay:#{invoice.provider_invoice_id}:#{payment_method_id}"
      )

    params = %{payment_method: payment_method_id}

    case provider.pay_invoice(invoice.provider_invoice_id, params, req_opts) do
      {:ok, raw_invoice} ->
        handle_paid_invoice(invoice, raw_invoice, payment_method_id, opts)

      {:error, %{transient?: true} = err} ->
        {:error, err}

      {:error, err} ->
        log_non_transient_failure(invoice, payment_method_id, err)
        {:ok, :skipped}
    end
  end

  defp handle_paid_invoice(invoice, raw_invoice, payment_method_id, opts) do
    sync_opts = Keyword.merge(opts, account_id: invoice.account_id, lock: false)

    with {:ok, updated} <- Sync.sync_invoice(raw_invoice, sync_opts) do
      Audit.invoice_retried(Audit.stripe_actor(invoice.account_id), updated.id, %{
        provider_invoice_id: updated.provider_invoice_id,
        payment_method_id: payment_method_id,
        status: updated.status
      })

      {:ok, :paid}
    end
  end

  defp log_non_transient_failure(invoice, payment_method_id, err) do
    summary = safe_error_summary(err)

    Logger.info(
      "GoodBase.Payments.Dunning skipped open invoice #{invoice.provider_invoice_id} retry with #{payment_method_id}: #{summary}"
    )
  end

  defp safe_error_summary(err) when is_map(err) do
    err
    |> Map.take([:status, :type, :code, :message])
    |> inspect()
  end

  defp safe_error_summary(err), do: inspect(err)

  defp open_invoices(account_id) do
    from(i in Invoice,
      where:
        i.account_id == ^account_id and
          i.status == "open" and
          i.collection_method == "charge_automatically" and
          (i.attempt_count > 0 or not is_nil(i.payment_failed_at)),
      order_by: [asc: i.inserted_at]
    )
    |> Repo.all()
  end
end
