defmodule GoodBase.Payments.Stripe.Events.Checkout do
  @moduledoc """
  Handles Stripe v2 thin events for Checkout Sessions (`v1.checkout.session.*`).

  Refetches the Checkout Session with `customer` and `subscription` expanded
  under an advisory lock, then mirrors the customer and subscription state.
  """

  alias GoodBase.Payments
  alias GoodBase.Payments.{Orders, Sync}

  @handled_types [
    "v1.checkout.session.completed",
    "v1.checkout.session.expired",
    "v1.checkout.session.async_payment_succeeded",
    "v1.checkout.session.async_payment_failed"
  ]

  @doc "Returns the Stripe thin event types handled by this module."
  @spec event_types() :: [String.t()]
  def event_types, do: @handled_types

  @doc "Processes a thin `v1.checkout.session.*` event."
  @spec handle(map(), keyword()) ::
          :ok | :ignore | {:error, :permanent, term()} | {:error, term()}
  def handle(payload, opts \\ [])

  def handle(
        %{"type" => type, "related_object" => %{"id" => session_id, "url" => url}} = payload,
        opts
      )
      when type in @handled_types and is_binary(session_id) and is_binary(url) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    req_opts = request_opts(payload, opts)

    fetch_url =
      append_expansions(url, ["customer", "subscription", "payment_intent.latest_charge"])

    with {:ok, session} <- provider.fetch_resource(fetch_url, req_opts) do
      lock_key = Sync.lock_key_for_resource(session, "checkout:" <> session_id)

      Sync.with_sync_lock(lock_key, opts, fn ->
        sync_session(type, session, payload, opts)
      end)
    end
  end

  def handle(_payload, _opts), do: :ignore

  defp sync_session("v1.checkout.session.expired", session, _payload, _opts) do
    account_id = session["client_reference_id"] || get_in(session, ["metadata", "account_id"])

    if is_binary(account_id) and match?({:ok, _}, Ecto.UUID.cast(account_id)) do
      Sync.clear_open_checkout(account_id, session["id"])
    end

    :ok
  end

  defp sync_session(_type, session, payload, opts) do
    account_id = session["client_reference_id"] || get_in(session, ["metadata", "account_id"])

    sync_opts =
      Keyword.merge(opts,
        account_id: account_id,
        event_id: payload["id"],
        event_type: payload["type"],
        lock: false
      )

    with :ok <- maybe_sync_customer(session["customer"], sync_opts),
         :ok <- maybe_sync_subscription(session["subscription"], sync_opts),
         :ok <- maybe_sync_order(session, sync_opts) do
      if is_binary(account_id) and match?({:ok, _}, Ecto.UUID.cast(account_id)) and
           session["mode"] == "subscription" do
        Sync.clear_open_checkout(account_id, session["id"])
      end

      :ok
    end
  end

  defp maybe_sync_customer(customer, sync_opts) when is_map(customer) do
    case Sync.sync_customer(customer, sync_opts) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp maybe_sync_customer(_other, _sync_opts), do: :ok

  defp maybe_sync_subscription(subscription, sync_opts) when is_map(subscription) do
    case Sync.sync_subscription(subscription, sync_opts) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp maybe_sync_subscription(_other, _sync_opts), do: :ok

  defp maybe_sync_order(%{"mode" => "payment"} = session, sync_opts) do
    case Orders.sync_checkout_session(session, sync_opts) do
      {:ok, _order} -> :ok
      error -> error
    end
  end

  defp maybe_sync_order(_session, _sync_opts), do: :ok

  defp append_expansions(url, expansions) do
    sep = if String.contains?(url, "?"), do: "&", else: "?"
    query = Enum.map_join(expansions, "&", &"expand[]=#{URI.encode_www_form(&1)}")
    url <> sep <> query
  end

  defp request_opts(payload, opts) do
    base = Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options])

    case payload["context"] do
      ctx when is_binary(ctx) and ctx != "" -> Keyword.put(base, :context, ctx)
      _ -> base
    end
  end
end
