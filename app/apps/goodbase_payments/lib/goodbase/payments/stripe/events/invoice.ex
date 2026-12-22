defmodule GoodBase.Payments.Stripe.Events.Invoice do
  @moduledoc """
  Handles Stripe v2 thin events for invoices (`v1.invoice.*`).

  Refetches the invoice via `related_object.url` under an advisory lock and
  delegates to `GoodBase.Payments.Sync.sync_invoice/2`.
  """

  alias GoodBase.Payments
  alias GoodBase.Payments.{Sync, UsageReporter}

  @handled_types [
    "v1.invoice.created",
    "v1.invoice.paid",
    "v1.invoice.payment_failed",
    "v1.invoice.payment_action_required",
    "v1.invoice.finalized"
  ]

  @doc "Returns the Stripe thin event types handled by this module."
  @spec event_types() :: [String.t()]
  def event_types, do: @handled_types

  @doc "Processes a thin `v1.invoice.*` event."
  @spec handle(map(), keyword()) ::
          :ok | :ignore | {:error, :permanent, term()} | {:error, term()}
  def handle(payload, opts \\ [])

  def handle(
        %{"type" => type, "related_object" => %{"id" => inv_id, "url" => url}} = payload,
        opts
      )
      when type in @handled_types and is_binary(inv_id) and is_binary(url) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    req_opts = request_opts(payload, opts)

    Sync.with_sync_lock("invoice:" <> inv_id, opts, fn ->
      with {:ok, raw_invoice} <- provider.fetch_resource(url, req_opts),
           {:ok, invoice} <-
             Sync.sync_invoice(
               raw_invoice,
               Keyword.merge(opts, event_type: type, event_id: payload["id"], lock: false)
             ),
           :ok <- maybe_flush_draft_usage(type, raw_invoice, invoice.account_id, req_opts, opts) do
        :ok
      end
    end)
  end

  def handle(_payload, _opts), do: :ignore

  defp maybe_flush_draft_usage(
         "v1.invoice.created",
         %{"status" => "draft"},
         account_id,
         req_opts,
         opts
       ) do
    flush_opts = Keyword.merge(opts, req_opts)

    case UsageReporter.flush_account(account_id, flush_opts) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_flush_draft_usage(_type, _raw, _account_id, _req_opts, _opts), do: :ok

  defp request_opts(payload, opts) do
    base = Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options])

    case payload["context"] do
      ctx when is_binary(ctx) and ctx != "" -> Keyword.put(base, :context, ctx)
      _ -> base
    end
  end
end
