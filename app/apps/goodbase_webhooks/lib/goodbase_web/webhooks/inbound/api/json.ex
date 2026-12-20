defmodule GoodBaseWeb.Webhooks.Inbound.Api.JSON do
  @moduledoc """
  JSON shapes for the superadmin inbound webhooks API. No function here
  includes a signing secret except `created_endpoint/1` and `secrets/1`.
  """

  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.{Attempt, Endpoint, Event, Grant}

  @doc "Formats one registered inbound handler."
  @spec handler(map()) :: map()
  def handler(h) do
    %{
      key: h.key,
      plugin_id: Map.get(h, :plugin_id),
      plugin_activation: Map.get(h, :plugin_activation),
      plugin_capability: Map.get(h, :plugin_capability),
      plugin_contract_id: Map.get(h, :plugin_contract_id),
      name: h.name,
      description: h.description,
      scope: Atom.to_string(h.scope),
      verifier_mode: Atom.to_string(h.verifier_mode),
      auth_type: h.auth_type && Atom.to_string(h.auth_type),
      auth_config: h.auth_config || %{},
      action: Map.get(h, :action, false),
      permissions: Map.get(h, :permissions, [])
    }
  end

  @doc "Formats an action grant: which service account an endpoint's events run as."
  @spec grant(Grant.t()) :: map()
  def grant(%Grant{} = g) do
    %{
      id: g.id,
      endpoint_id: g.endpoint_id,
      service_account_id: g.service_account_id,
      service_account_generation: g.service_account_generation,
      handler: g.handler,
      permissions: g.permissions,
      created_by_id: g.created_by_id,
      inserted_at: g.inserted_at,
      revoked_at: g.revoked_at,
      revoked_by_id: g.revoked_by_id,
      revoke_reason: g.revoke_reason
    }
  end

  @doc "Formats an inbound endpoint, without its signing secret."
  @spec endpoint(Endpoint.t()) :: map()
  def endpoint(%Endpoint{} = ep), do: endpoint(ep, Inbound.availability(ep))

  @doc "Formats a page of inbound endpoints."
  @spec endpoints([Endpoint.t()]) :: [map()]
  def endpoints(rows) do
    results = Inbound.availability_by_id(rows)
    Enum.map(rows, &endpoint(&1, Map.fetch!(results, &1.id)))
  end

  defp endpoint(ep, result) do
    %{
      id: ep.id,
      name: ep.name,
      description: ep.description,
      url: Inbound.endpoint_url(ep),
      handler: ep.handler,
      plugin_id: ep.plugin_id,
      plugin_activation: ep.plugin_activation,
      plugin_capability: ep.plugin_capability,
      plugin_contract_id: ep.plugin_contract_id,
      availability: availability(result),
      auth_type: Atom.to_string(ep.auth_type),
      auth_config: ep.auth_config || %{},
      enabled: ep.enabled,
      current_grant_id: ep.current_grant_id,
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
  def event(%Event{} = ev), do: event(ev, Inbound.availability(ev))

  @doc "Formats a page of inbound events."
  @spec events([Event.t()]) :: [map()]
  def events(rows) do
    results = Inbound.availability_by_id(rows)
    Enum.map(rows, &event(&1, Map.fetch!(results, &1.id)))
  end

  defp event(ev, result) do
    %{
      id: ev.id,
      endpoint_id: ev.endpoint_id,
      grant_id: ev.grant_id,
      handler: ev.handler,
      plugin_id: ev.plugin_id,
      plugin_activation: ev.plugin_activation,
      plugin_capability: ev.plugin_capability,
      plugin_contract_id: ev.plugin_contract_id,
      availability: availability(result),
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

  defp availability(result) do
    case result do
      :ok -> "available"
      {:error, reason} -> Atom.to_string(reason)
    end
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
