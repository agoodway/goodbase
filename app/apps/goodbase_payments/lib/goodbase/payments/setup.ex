defmodule GoodBase.Payments.Setup do
  @moduledoc """
  `GoodBase.Setup.Provider` for Payments: checks the Stripe key, catalog
  prices, the Stripe inbound endpoint, the Stripe v2 Event Destination that
  feeds it, and the first processed event.

  Only `event_destination` is a remote check, and it makes exactly one Stripe
  request. `run/3` creates the inbound endpoint, creates or updates the Event
  Destination and stores its `whsec_` secret on the endpoint, and sends a
  test ping, so nobody pastes a signing secret by hand.

  Stripe returns a destination's signing secret only in its create response
  and has no API to read or roll it later. So after creating one, `run/3`
  writes `metadata.goodbase_secret_check`, an HMAC of the destination id
  keyed by the secret it stored. A destination whose check does not match the
  endpoint's current secret, such as one another environment created, is
  blocked until a superadmin deletes it in Stripe.

  `config :goodbase_payments, GoodBase.Payments.Setup,
  require_event_destination: false` makes the destination step optional, for
  local development that forwards events through the Stripe CLI.
  """

  @behaviour GoodBase.Setup.Provider

  import Ecto.Query

  alias GoodBase.Payments.{Catalog, PriceCache}
  alias GoodBase.Payments.Stripe.{Client, WebhookHandler}
  alias GoodBase.Repo
  alias GoodBase.Setup.Step
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.Endpoint
  alias GoodBase.Webhooks.Inbound.Event
  alias GoodBaseWeb.WebhookReceiver

  @destinations_path "/v2/core/event_destinations"
  @permission_detail "Restricted key needs Event Destinations: Write"
  @secret_check "goodbase_secret_check"
  @receiver_detail "The receiver answers 404: add `config :goodbase_web, " <>
                     ":webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug` " <>
                     "to app/config/user_app.exs and restart."

  @impl true
  def label, do: "Payments"

  @impl true
  def steps(opts) do
    endpoint = stripe_endpoint()
    destination = destination_step(endpoint, Keyword.get(opts, :remote, true))

    [
      stripe_key_step(),
      prices_step(),
      endpoint_step(endpoint),
      destination,
      first_event_step(endpoint, destination)
    ]
  end

  @impl true
  def run(scope, "webhook_endpoint", _params) do
    case Inbound.create_endpoint(scope, %{"name" => "Stripe", "handler" => "stripe"}) do
      {:ok, _endpoint} -> :ok
      {:error, _} = error -> error
    end
  end

  def run(scope, "event_destination", _params) do
    with {:ok, endpoint} <- fetch_endpoint(),
         {:ok, destinations} <- list_destinations() do
      url = Inbound.endpoint_url(endpoint)

      case find_destination(destinations, url) do
        {:ok, destination} -> repair_destination(destination, endpoint)
        {:error, :no_event_destination} -> create_destination(scope, endpoint, url)
      end
    end
  end

  def run(_scope, "first_event", _params) do
    with {:ok, endpoint} <- fetch_endpoint(),
         {:ok, destinations} <- list_destinations(),
         {:ok, destination} <- find_destination(destinations, Inbound.endpoint_url(endpoint)),
         {:ok, _} <- stripe(:post, "#{@destinations_path}/#{destination["id"]}/ping", %{}) do
      :persistent_term.put({__MODULE__, :pinged, endpoint.id}, DateTime.utc_now(:second))
    end
  end

  def run(_scope, _step_id, _params), do: {:error, :unknown_step}

  ## Steps

  defp stripe_key_step do
    if secret_key?() do
      %Step{id: "stripe_key", label: "Stripe secret key", status: :done}
    else
      %Step{
        id: "stripe_key",
        label: "Stripe secret key",
        status: :blocked,
        detail: "Set STRIPE_SECRET_KEY to a restricted key (rk_test_... or rk_live_...)."
      }
    end
  end

  defp prices_step do
    plan_keys =
      for plan <- Catalog.plans(),
          interval <- [:monthly, :annual],
          keys = Catalog.plan_lookup_keys(plan, interval),
          keys != [],
          not PriceCache.plan_checkout_ready?(plan.key, interval),
          do: keys

    product_keys =
      for product <- Catalog.products(),
          not PriceCache.product_checkout_ready?(product.key),
          do: [product.price]

    missing =
      (plan_keys ++ product_keys)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.reject(&match?({:ok, _}, PriceCache.fetch(&1)))
      |> Enum.sort()

    case missing do
      [] ->
        %Step{id: "prices", label: "Stripe prices", status: :done}

      keys ->
        %Step{
          id: "prices",
          label: "Stripe prices",
          status: :todo,
          detail: "No active Stripe Price for lookup keys: #{Enum.join(keys, ", ")}"
        }
    end
  end

  defp endpoint_step(endpoint) do
    if WebhookReceiver.plug() do
      stored_endpoint_step(endpoint)
    else
      %Step{
        id: "webhook_endpoint",
        label: "Stripe inbound webhook endpoint",
        status: :blocked,
        detail: @receiver_detail
      }
    end
  end

  defp stored_endpoint_step(nil) do
    %Step{
      id: "webhook_endpoint",
      label: "Stripe inbound webhook endpoint",
      status: :todo,
      detail: "No enabled installation endpoint with handler stripe.",
      action: :auto
    }
  end

  defp stored_endpoint_step(%Endpoint{}) do
    %Step{id: "webhook_endpoint", label: "Stripe inbound webhook endpoint", status: :done}
  end

  defp destination_step(endpoint, remote?) do
    step = %Step{
      id: "event_destination",
      label: "Stripe Event Destination",
      status: :unknown,
      required: require_event_destination?()
    }

    cond do
      not remote? ->
        step

      is_nil(endpoint) ->
        %{step | status: :todo, detail: "Create the Stripe inbound webhook endpoint first."}

      true ->
        check_destination(step, endpoint)
    end
  end

  defp check_destination(step, endpoint) do
    url = Inbound.endpoint_url(endpoint)

    case list_destinations() do
      {:ok, destinations} ->
        case find_destination(destinations, url) do
          {:ok, destination} ->
            destination_status(step, destination, endpoint)

          {:error, _} ->
            %{step | status: :todo, detail: "No destination sends to #{url}", action: :auto}
        end

      {:error, :permission_denied} ->
        %{step | status: :blocked, detail: @permission_detail}

      {:error, :missing_secret_key} ->
        %{step | status: :blocked, detail: "Set STRIPE_SECRET_KEY first."}

      {:error, reason} ->
        %{step | status: :error, detail: error_detail(reason)}
    end
  end

  defp destination_status(step, destination, endpoint) do
    missing = missing_events(destination)

    cond do
      destination["event_payload"] != "thin" ->
        %{
          step
          | status: :blocked,
            detail:
              "Destination #{destination["id"]} sends snapshot payloads. " <>
                "Delete it in Stripe Workbench, then fix this step."
        }

      not vouched?(destination, endpoint) ->
        %{
          step
          | status: :blocked,
            detail:
              "Destination #{destination["id"]} signs with a secret this app did not store, " <>
                "so every event would be rejected. Delete it in Stripe Workbench, " <>
                "then click Fix it to create a fresh one."
        }

      missing != [] ->
        %{
          step
          | status: :todo,
            detail: "Missing event types: #{Enum.join(missing, ", ")}",
            action: :auto
        }

      destination["status"] == "disabled" ->
        %{
          step
          | status: :todo,
            detail: "Destination #{destination["id"]} is disabled.",
            action: :auto
        }

      true ->
        %{step | status: :done, detail: "Destination #{destination["id"]}"}
    end
  end

  defp first_event_step(nil, _destination) do
    %Step{
      id: "first_event",
      label: "First Stripe event received",
      status: :todo,
      detail: "Create the Stripe inbound webhook endpoint first."
    }
  end

  # The ping needs the key and a matching destination, so Fix it is offered
  # only once the destination step is done.
  defp first_event_step(%Endpoint{id: id}, destination) do
    step = %Step{id: "first_event", label: "First Stripe event received", status: :todo}

    cond do
      Repo.exists?(from e in Event, where: e.endpoint_id == ^id and e.status == :processed) ->
        %{step | status: :done}

      not secret_key?() ->
        %{step | status: :blocked, detail: "Set STRIPE_SECRET_KEY first."}

      destination.status != :done ->
        %{
          step
          | detail: "Fix the Stripe Event Destination step first, or send an event yourself."
        }

      true ->
        %{step | detail: waiting_detail(id), action: :auto}
    end
  end

  defp waiting_detail(endpoint_id) do
    case :persistent_term.get({__MODULE__, :pinged, endpoint_id}, nil) do
      nil ->
        "No processed Stripe event yet. Fix it sends a test ping from the Event Destination."

      at ->
        "Ping sent at #{Calendar.strftime(at, "%H:%M:%S")} UTC; waiting for it to arrive. " <>
          "If it never does, check /admin/inbound-webhooks for rejected deliveries."
    end
  end

  ## Event Destinations

  defp create_destination(scope, endpoint, url) do
    params = %{
      "name" => "GoodBase",
      "type" => "webhook_endpoint",
      "event_payload" => "thin",
      "events_from" => ["@self"],
      "enabled_events" => WebhookHandler.subscribed_event_types(),
      "webhook_endpoint" => %{"url" => url},
      "include" => ["webhook_endpoint.signing_secret"]
    }

    with {:ok, created} <-
           stripe(:post, @destinations_path, params,
             idempotency_key: "goodbase-event-destination-#{endpoint.id}"
           ),
         {:ok, secret} <- signing_secret(created),
         {:ok, _endpoint} <-
           Inbound.rotate_secret(scope, endpoint.id, %{"secret" => secret, "overlap_hours" => 0}),
         {:ok, _} <-
           stripe(:post, "#{@destinations_path}/#{created["id"]}", %{
             "metadata" => %{@secret_check => secret_check(secret, created["id"])}
           }) do
      :ok
    end
  end

  defp repair_destination(destination, endpoint) do
    if vouched?(destination, endpoint) do
      with :ok <- update_events(destination, missing_events(destination)),
           do: enable(destination)
    else
      {:error, :unverified_destination}
    end
  end

  defp update_events(_destination, []), do: :ok

  defp update_events(destination, missing) do
    events = Enum.uniq(List.wrap(destination["enabled_events"]) ++ missing)

    case stripe(:post, "#{@destinations_path}/#{destination["id"]}", %{"enabled_events" => events}) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp enable(%{"status" => "disabled", "id" => id}) do
    case stripe(:post, "#{@destinations_path}/#{id}/enable", %{}) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp enable(_destination), do: :ok

  # Stripe returns webhook_endpoint.url as null unless the list asks for it,
  # and v2 rejects `include[]=`, so the index is spelled out.
  defp list_destinations do
    params = %{"limit" => 100, "include[0]" => "webhook_endpoint.url"}

    case stripe(:get, @destinations_path, params) do
      {:ok, %{"data" => data}} when is_list(data) -> {:ok, data}
      {:ok, _other} -> {:ok, []}
      {:error, _} = error -> error
    end
  end

  defp find_destination(destinations, url) do
    case Enum.find(destinations, &(get_in(&1, ["webhook_endpoint", "url"]) == url)) do
      nil -> {:error, :no_event_destination}
      destination -> {:ok, destination}
    end
  end

  defp vouched?(destination, %Endpoint{secret: secret}) when is_binary(secret) do
    check = get_in(destination, ["metadata", @secret_check])

    is_binary(check) and
      Plug.Crypto.secure_compare(check, secret_check(secret, destination["id"]))
  end

  defp vouched?(_destination, _endpoint), do: false

  defp secret_check(secret, destination_id) do
    :hmac
    |> :crypto.mac(:sha256, secret, destination_id)
    |> Base.encode16(case: :lower)
  end

  defp missing_events(destination) do
    WebhookHandler.subscribed_event_types() -- List.wrap(destination["enabled_events"])
  end

  defp signing_secret(%{"webhook_endpoint" => %{"signing_secret" => "whsec_" <> _ = secret}}),
    do: {:ok, secret}

  defp signing_secret(_created), do: {:error, :missing_signing_secret}

  defp stripe(method, path, params, opts \\ []) do
    case Client.request(method, path, Keyword.put(opts, :params, params)) do
      {:error, %{status: 403}} -> {:error, :permission_denied}
      other -> other
    end
  end

  ## Helpers

  defp stripe_endpoint do
    from(ep in Endpoint,
      where: ep.handler == "stripe" and is_nil(ep.account_id) and ep.enabled,
      order_by: [asc: ep.inserted_at],
      limit: 1
    )
    |> Repo.one()
  end

  defp fetch_endpoint do
    case stripe_endpoint() do
      nil -> {:error, :no_stripe_endpoint}
      endpoint -> {:ok, endpoint}
    end
  end

  defp secret_key? do
    key = Keyword.get(Client.config(), :secret_key)
    is_binary(key) and String.trim(key) != ""
  end

  defp require_event_destination? do
    :goodbase_payments
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:require_event_destination, true)
  end

  defp error_detail(%{status: status, message: message}) when is_binary(message),
    do: String.slice("Stripe returned #{status}: #{message}", 0, 200)

  defp error_detail(%{status: status}), do: "Stripe returned #{inspect(status)}"
  defp error_detail(reason), do: "Stripe request failed: #{inspect(reason, limit: 5)}"
end
