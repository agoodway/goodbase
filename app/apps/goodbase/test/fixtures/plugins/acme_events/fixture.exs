defmodule AcmeEvents.Plugin do
  @moduledoc false

  def manifest do
    %{
      "format" => 1,
      "id" => "acme.events",
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "services" => [],
      "handlers" => [],
      "schema" => nil
    }
  end

  def handle(_, _, _, _), do: {:error, :unknown}
end

defmodule AcmeEvents.Receipt do
  @moduledoc false

  def extract_metadata(_, %{"id" => id, "type" => type}) when is_binary(id) and is_binary(type) do
    if String.trim(id) == "" or String.trim(type) == "",
      do: {:error, :invalid_payload},
      else: %{external_id: id, event_type: type}
  end

  def extract_metadata(_, _), do: {:error, :invalid_payload}

  def handle_event(%{event_type: "item.created"} = event) do
    namespace = if event.account_id, do: "account/" <> event.account_id, else: "installation"

    GoodBase.Repo.query!(
      "INSERT INTO acme_receipts VALUES ($1, $2) ON CONFLICT DO NOTHING",
      [namespace, event.external_id]
    )

    :ok
  end

  def handle_event(%{event_type: "item.failed"} = event) do
    :ok = handle_event(%{event | event_type: "item.created"})
    {:error, :permanent, "private detail"}
  end

  def handle_event(_), do: :ignore
end

for {handler, scope, verifier, adapter} <- [
      {AcmeEvents.Inbound, :account, :standard_webhooks, Shop.EventsAdapter},
      {AcmeEvents.Global, :installation, :standard_webhooks, Shop.GlobalAdapter},
      {AcmeEvents.Dual, :both, :standard_webhooks, Shop.DualAdapter},
      {AcmeEvents.Custom, :account, :custom, Shop.CustomAdapter}
    ] do
  defmodule handler do
    @scope scope
    use GoodBase.Webhooks.Inbound.Handler,
      key: "acme_events",
      name: "Acme events",
      scope: @scope,
      sensitive_headers: ["X-Acme-Signature"]

    @impl true
    defdelegate extract_metadata(conn, payload), to: AcmeEvents.Receipt
    @impl true
    defdelegate handle_event(event), to: AcmeEvents.Receipt

    if verifier == :custom do
      defoverridable verifier: 0
      @impl true
      def verifier, do: :custom

      @impl true
      def verify(conn, raw, secrets) do
        signature = List.first(Plug.Conn.get_req_header(conn, "x-acme-signature"), "")

        valid =
          Enum.any?(secrets, fn secret ->
            expected = :crypto.mac(:hmac, :sha256, secret, raw) |> Base.encode64()
            Plug.Crypto.secure_compare(expected, signature)
          end)

        if valid, do: :ok, else: {:error, :invalid_signature}
      end
    end
  end

  defmodule adapter do
    @behaviour GoodBase.Plugins.Adapter
    @handler handler
    @impl true
    def services, do: []
    @impl true
    def call(_, _, _, _), do: {:error, :forbidden}
    @impl true
    def extensions,
      do: %{inbound_webhooks: [%{id: "receive_events", handler: @handler, version: 1}]}
  end
end
