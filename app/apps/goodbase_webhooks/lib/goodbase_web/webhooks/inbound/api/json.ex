defmodule GoodBaseWeb.Webhooks.Inbound.Api.JSON do
  @moduledoc """
  JSON shapes for the superadmin inbound webhooks API. No function here
  includes a signing secret except `created_endpoint/1` and `secrets/1`.
  """

  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.{Attempt, Endpoint, Event}

  @doc "Formats one registered inbound handler."
  @spec handler(map()) :: map()
  def handler(h) do
    %{
      key: h.key,
      name: h.name,
      description: h.description,
      scope: Atom.to_string(h.scope),
      verifier_mode: Atom.to_string(h.verifier_mode),
      auth_type: h.auth_type && Atom.to_string(h.auth_type),
      auth_config: h.auth_config || %{}
    }
  end

  @doc "Formats an inbound endpoint, without its signing secret."
  @spec endpoint(Endpoint.t()) :: map()
  def endpoint(%Endpoint{} = ep) do
    %{
      id: ep.id,
      name: ep.name,
      description: ep.description,
      url: Inbound.endpoint_url(ep),
      handler: ep.handler,
      auth_type: Atom.to_string(ep.auth_type),
      auth_config: ep.auth_config || %{},
      enabled: ep.enabled,
      last_received_at: ep.last_received_at,
      inserted_at: ep.inserted_at,
      updated_at: ep.updated_at
    }
  end

  @doc "Formats a newly created inbound endpoint with its secret, shown once."
  @spec created_endpoint(Endpoint.t()) :: map()
  def created_endpoint(%Endpoint{} = ep), do: Map.put(endpoint(ep), :secret, ep.secret)

  @doc "Formats revealed or rotated signing secrets."
  @spec secrets(map()) :: map()
  def secrets(s), do: Map.take(s, [:secret, :previous_secret, :previous_secret_expires_at])

  @doc "Formats an inbound event summary."
  @spec event(Event.t()) :: map()
  def event(%Event{} = ev) do
    %{
      id: ev.id,
      endpoint_id: ev.endpoint_id,
      handler: ev.handler,
      external_id: ev.external_id,
      event_type: ev.event_type,
      status: Atom.to_string(ev.status),
      attempt_count: ev.attempt_count,
      next_attempt_at: ev.next_attempt_at,
      processed_at: ev.processed_at,
      last_error: ev.last_error,
      received_at: ev.received_at
    }
  end

  @doc "Formats an inbound event with its raw body, sanitized headers, and attempts."
  @spec event_detail(Event.t()) :: map()
  def event_detail(%Event{} = ev) do
    Map.merge(event(ev), %{
      raw_body: ev.raw_body,
      headers: ev.headers || %{},
      attempts: Enum.map(ev.attempts, &attempt/1)
    })
  end

  defp attempt(%Attempt{} = a) do
    %{
      attempted_at: a.attempted_at,
      manual: a.manual,
      outcome: Atom.to_string(a.outcome),
      duration_ms: a.duration_ms,
      error: a.error
    }
  end
end
