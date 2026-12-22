defmodule GoodBase.Payments.Stripe.WebhookHandler do
  @moduledoc """
  `GoodBase.Webhooks.Inbound.Handler` for Stripe v2 Core Events (thin payloads).

  Register via `config :goodbase_webhooks, :extra_inbound_handlers, stripe: GoodBase.Payments.Stripe.WebhookHandler`.
  """

  use GoodBase.Webhooks.Inbound.Handler,
    key: "stripe",
    name: "Stripe",
    description: "Receives Stripe v2 thin billing events and syncs account subscriptions.",
    scope: :installation,
    verifier: :custom,
    sensitive_headers: ["stripe-signature"]

  alias GoodBase.Payments.Stripe.{Client, Events, Signature}

  @event_modules [
    Events.Checkout,
    Events.Subscription,
    Events.Invoice,
    Events.Customer,
    Events.Meter,
    Events.Charge
  ]

  @doc "Returns every Stripe thin event type subscribed by this handler."
  @spec subscribed_event_types() :: [String.t()]
  def subscribed_event_types do
    Enum.flat_map(@event_modules, & &1.event_types()) ++ ["v2.core.event_destination.ping"]
  end

  @impl true
  def verify(conn, raw_body, secrets) do
    Signature.verify(conn, raw_body, secrets)
  end

  @impl true
  def extract_metadata(_conn, %{"id" => id, "type" => type})
      when is_binary(id) and id != "" and is_binary(type) and type != "" do
    %{external_id: id, event_type: type}
  end

  def extract_metadata(_conn, _payload), do: {:error, :invalid_payload}

  @impl true
  def handle_event(event), do: handle_event(event, [])

  @doc "Processes a verified Stripe thin event with optional test/reconcile overrides."
  @spec handle_event(map(), keyword()) :: GoodBase.Webhooks.Inbound.Handler.handle_result()
  def handle_event(%{payload: payload}, opts) when is_map(payload) do
    event_type = payload["type"] || "unknown"

    :telemetry.span([:goodbase_payments, :event], %{event_type: event_type}, fn ->
      result = dispatch_payload(payload, opts)

      status_tag =
        case result do
          :ok -> :ok
          :ignore -> :ignored
          {:error, :permanent, _} -> :permanent_error
          {:error, _} -> :transient_error
        end

      {result, %{event_type: event_type, result: status_tag}}
    end)
  end

  def handle_event(_event, _opts), do: {:error, :permanent, :invalid_payload}

  defp dispatch_payload(%{"type" => "v2.core.event_destination.ping"} = payload, opts) do
    check_livemode(payload, opts)
  end

  defp dispatch_payload(%{"type" => type} = payload, opts) when is_binary(type) do
    with :ok <- check_livemode(payload, opts),
         :ok <- validate_related_object_url(payload) do
      route_to_module(type, payload, opts)
      |> normalize_error()
    end
  end

  defp dispatch_payload(_payload, _opts), do: {:error, :permanent, :invalid_payload}

  defp route_to_module(type, payload, opts) do
    case Enum.find(@event_modules, &(type in &1.event_types())) do
      nil -> :ignore
      mod -> mod.handle(payload, opts)
    end
  end

  defp check_livemode(%{"livemode" => event_livemode}, opts) when is_boolean(event_livemode) do
    expected = Keyword.get_lazy(opts, :livemode, fn -> Client.livemode?(opts) end)

    if event_livemode == expected do
      :ok
    else
      {:error, :permanent, :livemode_mismatch}
    end
  end

  defp check_livemode(_payload, _opts), do: :ok

  defp validate_related_object_url(%{"related_object" => %{"url" => url}}) when is_binary(url) do
    if Client.valid_api_path?(url) do
      :ok
    else
      {:error, :permanent, :invalid_related_object_url}
    end
  end

  defp validate_related_object_url(_payload), do: :ok

  defp normalize_error(:ok), do: :ok
  defp normalize_error(:ignore), do: :ignore
  defp normalize_error({:error, :permanent, _} = err), do: err
  defp normalize_error({:error, %{transient?: false} = err}), do: {:error, :permanent, err}
  defp normalize_error({:error, reason}), do: {:error, reason}
end
