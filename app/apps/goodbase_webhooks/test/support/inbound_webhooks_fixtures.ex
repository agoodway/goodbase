defmodule GoodBase.InboundWebhooksFixtures do
  @moduledoc """
  Test fixtures for inbound webhook endpoints and events. Inserts directly,
  bypassing superadmin checks and audit logs.
  """

  alias GoodBase.Accounts.ServiceAccount
  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound.{Endpoint, Event, Grant}

  @doc "Inserts an installation-wide inbound endpoint (default handler `example`)."
  @spec inbound_endpoint_fixture(keyword() | map()) :: Endpoint.t()
  def inbound_endpoint_fixture(attrs \\ []) do
    attrs = Map.new(attrs)
    auth_type = Map.get(attrs, :auth_type, :standard_webhooks)

    %Endpoint{
      account_id: Map.get(attrs, :account_id),
      name: Map.get(attrs, :name, "Inbound Endpoint #{System.unique_integer([:positive])}"),
      description: Map.get(attrs, :description),
      token: Map.get(attrs, :token, Endpoint.new_token()),
      handler: Map.get(attrs, :handler, "example"),
      auth_type: auth_type,
      auth_config: Map.get(attrs, :auth_config, %{}),
      secret: Map.get(attrs, :secret, Endpoint.new_secret(auth_type)),
      previous_secret: Map.get(attrs, :previous_secret),
      previous_secret_expires_at: Map.get(attrs, :previous_secret_expires_at),
      enabled: Map.get(attrs, :enabled, true),
      last_received_at: Map.get(attrs, :last_received_at)
    }
    |> Repo.insert!()
  end

  @doc "Inserts a service account in `account_id` with direct `:permissions` (default none)."
  @spec inbound_service_account_fixture(Ecto.UUID.t(), keyword() | map()) :: ServiceAccount.t()
  def inbound_service_account_fixture(account_id, attrs \\ []) do
    attrs = Map.new(attrs)

    creator_id =
      Map.get_lazy(attrs, :creator_id, fn -> GoodBase.AccountsFixtures.user_fixture().id end)

    service =
      %ServiceAccount{
        account_id: account_id,
        creator_id: creator_id,
        name: Map.get(attrs, :name, "Service #{System.unique_integer([:positive])}"),
        purpose: Map.get(attrs, :purpose, "Inbound webhook tests"),
        reason: "Created",
        status: Map.get(attrs, :status, :active),
        generation: Map.get(attrs, :generation, 1)
      }
      |> Repo.insert!()

    for name <- Map.get(attrs, :permissions, []) do
      Repo.insert!(%ServiceAccount.Permission{
        account_id: account_id,
        service_account_id: service.id,
        name: name
      })
    end

    service
  end

  @doc """
  Inserts a grant binding account `endpoint` to `service_account` and, unless
  `current: false`, points the endpoint at it.
  """
  @spec inbound_grant_fixture(Endpoint.t(), ServiceAccount.t(), keyword() | map()) :: Grant.t()
  def inbound_grant_fixture(%Endpoint{} = endpoint, %ServiceAccount{} = service, attrs \\ []) do
    attrs = Map.new(attrs)

    grant =
      %Grant{
        account_id: Map.get(attrs, :account_id, endpoint.account_id),
        endpoint_id: endpoint.id,
        service_account_id: service.id,
        service_account_generation: service.generation,
        handler: Map.get(attrs, :handler, endpoint.handler),
        permissions: Map.get(attrs, :permissions, ["members:view"])
      }
      |> Repo.insert!()

    if Map.get(attrs, :current, true) do
      endpoint |> Ecto.Changeset.change(current_grant_id: grant.id) |> Repo.update!()
    end

    grant
  end

  @doc "Inserts an inbound webhook event for `endpoint`."
  @spec inbound_event_fixture(Endpoint.t(), keyword() | map()) :: Event.t()
  def inbound_event_fixture(%Endpoint{} = endpoint, attrs \\ []) do
    attrs = Map.new(attrs)
    now = Map.get(attrs, :received_at, DateTime.utc_now())

    %Event{
      endpoint_id: endpoint.id,
      account_id: endpoint.account_id,
      grant_id: Map.get(attrs, :grant_id),
      handler: Map.get(attrs, :handler, endpoint.handler),
      external_id: Map.get(attrs, :external_id),
      event_type: Map.get(attrs, :event_type, "example:ping"),
      status: Map.get(attrs, :status, :pending),
      raw_body: Map.get(attrs, :raw_body, ~s|{"type":"example:ping","data":{}}|),
      headers: Map.get(attrs, :headers, %{"content-type" => "application/json"}),
      attempt_count: Map.get(attrs, :attempt_count, 0),
      next_attempt_at: Map.get(attrs, :next_attempt_at, now),
      lease_until: Map.get(attrs, :lease_until),
      processed_at: Map.get(attrs, :processed_at),
      last_error: Map.get(attrs, :last_error),
      received_at: now
    }
    |> Repo.insert!()
  end
end
