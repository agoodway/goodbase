defmodule GoodBaseWeb.Webhooks.Api.JSON do
  @moduledoc """
  The JSON shapes of the webhooks API, shared with the MCP tools so both
  describe endpoints and deliveries the same way. No function here includes
  a signing secret except `secrets/1` and `created_endpoint/1`, and none
  includes an endpoint's auth header value.
  """

  alias GoodBase.Webhooks.{Attempt, Catalog, Delivery, Endpoint}

  @doc "An endpoint, without its secrets."
  @spec endpoint(Endpoint.t()) :: map()
  def endpoint(%Endpoint{} = e) do
    %{
      id: e.id,
      url: e.url,
      description: e.description,
      event_types: e.event_types,
      enabled: e.enabled,
      disabled_reason: e.disabled_reason && Atom.to_string(e.disabled_reason),
      disabled_at: e.disabled_at,
      failing_since: e.failing_since,
      auth_header: e.auth_header,
      auth_value_set: Endpoint.auth?(e),
      inserted_at: e.inserted_at,
      updated_at: e.updated_at
    }
  end

  @doc "A new endpoint with its secret, shown once."
  @spec created_endpoint(Endpoint.t()) :: map()
  def created_endpoint(%Endpoint{} = e), do: Map.put(endpoint(e), :secret, e.secret)

  @doc "The secrets `GoodBase.Webhooks.reveal_secret/2` returns."
  @spec secrets(map()) :: map()
  def secrets(secrets),
    do: Map.take(secrets, [:secret, :previous_secret, :previous_secret_expires_at])

  @doc "A delivery, as listed."
  @spec delivery(Delivery.t()) :: map()
  def delivery(%Delivery{} = d) do
    %{
      id: d.id,
      endpoint_id: d.endpoint_id,
      event_id: d.event_id,
      event_type: d.event.type,
      test: d.event.test,
      status: Atom.to_string(d.status),
      attempt_count: d.attempt_count,
      next_attempt_at: d.next_attempt_at,
      delivered_at: d.delivered_at,
      last_status_code: d.last_status_code,
      inserted_at: d.inserted_at
    }
  end

  @doc "A delivery with its event body and every attempt."
  @spec delivery_detail(Delivery.t()) :: map()
  def delivery_detail(%Delivery{} = d) do
    Map.merge(delivery(d), %{
      event: %{
        id: d.event.id,
        type: d.event.type,
        occurred_at: d.event.occurred_at,
        body: d.event.body
      },
      attempts: Enum.map(d.attempts, &attempt/1)
    })
  end

  defp attempt(%Attempt{} = a) do
    %{
      attempted_at: a.attempted_at,
      manual: a.manual,
      status_code: a.status_code,
      duration_ms: a.duration_ms,
      error: a.error,
      response_body: a.response_body
    }
  end

  @doc "The event type catalog, grouped by source."
  @spec event_types() :: [map()]
  def event_types do
    for {source, types} <- Catalog.grouped() do
      %{
        key: source.key(),
        name: source.name(),
        types:
          Enum.map(
            types,
            &%{name: &1.name, label: &1.label, description: &1.description, sample: &1.sample}
          )
      }
    end
  end
end
