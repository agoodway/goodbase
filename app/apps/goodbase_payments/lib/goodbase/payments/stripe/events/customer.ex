defmodule GoodBase.Payments.Stripe.Events.Customer do
  @moduledoc """
  Handles Stripe v2 thin events for customers and attached payment methods
  (`v1.customer.*`, `v1.payment_method.attached`).

  Refetches the customer resource under an advisory lock and mirrors the updated
  display snapshot (including `deleted: true` soft-delete timestamps).
  """

  alias GoodBase.Payments
  alias GoodBase.Payments.Sync

  @handled_types [
    "v1.customer.updated",
    "v1.customer.deleted",
    "v1.customer.invoice_settings_changed",
    "v1.payment_method.attached"
  ]

  @doc "Returns the Stripe thin event types handled by this module."
  @spec event_types() :: [String.t()]
  def event_types, do: @handled_types

  @doc "Processes a thin `v1.customer.*` or `v1.payment_method.attached` event."
  @spec handle(map(), keyword()) ::
          :ok | :ignore | {:error, :permanent, term()} | {:error, term()}
  def handle(payload, opts \\ [])

  def handle(
        %{
          "type" => "v1.payment_method.attached",
          "related_object" => %{"id" => pm_id, "url" => url}
        } = payload,
        opts
      )
      when is_binary(pm_id) and is_binary(url) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    req_opts = request_opts(payload, opts)

    with {:ok, pm} <- provider.fetch_resource(url, req_opts),
         cus_id when is_binary(cus_id) <- pm["customer"] do
      sync_customer_under_lock(provider, cus_id, "/v1/customers/#{cus_id}", nil, req_opts, opts)
    else
      nil -> :ok
      {:error, _} = err -> err
      {:error, :permanent, _} = err -> err
    end
  end

  def handle(
        %{"type" => type, "related_object" => %{"id" => cus_id, "url" => url}} = payload,
        opts
      )
      when type in @handled_types and is_binary(cus_id) and is_binary(url) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    req_opts = request_opts(payload, opts)
    sync_customer_under_lock(provider, cus_id, url, type, req_opts, opts)
  end

  def handle(_payload, _opts), do: :ignore

  defp sync_customer_under_lock(provider, cus_id, url, type, req_opts, opts) do
    Sync.with_sync_lock("customer:" <> cus_id, opts, fn ->
      fetch_and_sync_customer(provider, cus_id, url, type, req_opts, opts)
    end)
  end

  defp fetch_and_sync_customer(provider, cus_id, url, type, req_opts, opts) do
    sync_opts = Keyword.merge(opts, lock: false)

    case provider.fetch_resource(url, req_opts) do
      {:ok, raw_customer} ->
        normalize_sync_result(Sync.sync_customer(raw_customer, sync_opts))

      {:error, %{status: 404}} when type == "v1.customer.deleted" ->
        normalize_sync_result(Sync.sync_customer(%{"id" => cus_id, "deleted" => true}, sync_opts))

      error ->
        error
    end
  end

  defp normalize_sync_result({:ok, _}), do: :ok
  defp normalize_sync_result(error), do: error

  defp request_opts(payload, opts) do
    base = Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options])

    case payload["context"] do
      ctx when is_binary(ctx) and ctx != "" -> Keyword.put(base, :context, ctx)
      _ -> base
    end
  end
end
