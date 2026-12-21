defmodule GoodBase.Webhooks.MCP.EndpointTools do
  @moduledoc """
  MCP tools to manage the account's webhook endpoints, and to send one a
  test event.

  Only `create_webhook_endpoint` returns a signing secret, once. No tool
  reveals an existing secret: a person does that on the settings page, and a
  person or a service account through the API.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.MCP.{Context, Result}
  alias GoodBase.Webhooks
  alias GoodBaseWeb.Webhooks.Api.JSON

  access "list_webhook_event_types", scope: :read, permission: "webhooks:view"

  tool "list_webhook_event_types",
       "List the event types endpoints can subscribe to, grouped by source, with sample data" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      {:ok, Result.ok(%{sources: JSON.event_types()}), state}
    end)
  end

  access "list_webhook_endpoints", scope: :read, permission: "webhooks:view"

  tool "list_webhook_endpoints", "List the account's webhook endpoints, oldest first" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      reply(Webhooks.list_endpoints(scope()), state, fn endpoints ->
        %{endpoints: Enum.map(endpoints, &JSON.endpoint/1)}
      end)
    end)
  end

  access "get_webhook_endpoint", scope: :read, permission: "webhooks:view"

  tool "get_webhook_endpoint", "Get one webhook endpoint, without its secret" do
    param(:id, :string, required: true, description: "Endpoint id from list_webhook_endpoints")
    annotations(readOnlyHint: true)

    run(fn %{id: id}, state ->
      reply(Webhooks.get_endpoint(scope(), id), state, &JSON.endpoint/1)
    end)
  end

  access "create_webhook_endpoint", scope: :write, permission: "webhooks:manage"

  tool "create_webhook_endpoint",
       "Create a webhook endpoint. The result holds its signing secret once: MCP will not show it again, so pass it to the receiver now" do
    param(:url, :string, required: true, description: "Public HTTPS URL that receives events")

    param(:event_types, {:array, :string},
      required: true,
      description:
        "Exact event type names from list_webhook_event_types, or a whole source as \"key:*\""
    )

    param(:description, :string, description: "What the endpoint is for")

    param(:auth_header, :string,
      description:
        "A header sent with every delivery, such as Authorization, for a receiver that checks a fixed credential. Empty removes it"
    )

    param(:auth_value, :string,
      description:
        "That header's value, such as \"Bearer <token>\". Write-only: never shown again; omit to keep the stored one"
    )

    run(fn args, state ->
      attrs = Map.take(args, [:url, :event_types, :description, :auth_header, :auth_value])

      reply(Webhooks.create_endpoint(scope(), attrs), state, fn endpoint ->
        endpoint
        |> JSON.created_endpoint()
        |> Map.put(:note, "MCP will not show this secret again.")
      end)
    end)
  end

  access "update_webhook_endpoint", scope: :write, permission: "webhooks:manage"

  tool "update_webhook_endpoint",
       "Change a webhook endpoint. Only the fields given change. Turning it on sends its pending deliveries now" do
    param(:id, :string, required: true, description: "Endpoint id")
    param(:url, :string, description: "Public HTTPS URL that receives events")

    param(:event_types, {:array, :string},
      description:
        "Exact event type names from list_webhook_event_types, or a whole source as \"key:*\""
    )

    param(:description, :string, description: "What the endpoint is for")
    param(:enabled, :boolean, description: "Turn the endpoint on or off")

    param(:auth_header, :string,
      description:
        "A header sent with every delivery, such as Authorization, for a receiver that checks a fixed credential. Empty removes it"
    )

    param(:auth_value, :string,
      description:
        "That header's value, such as \"Bearer <token>\". Write-only: never shown again; omit to keep the stored one"
    )

    run(fn args, state ->
      attrs =
        Map.take(args, [:url, :event_types, :description, :enabled, :auth_header, :auth_value])

      reply(Webhooks.update_endpoint(scope(), args.id, attrs), state, &JSON.endpoint/1)
    end)
  end

  access "delete_webhook_endpoint", scope: :write, permission: "webhooks:manage"

  tool "delete_webhook_endpoint",
       "Delete a webhook endpoint with its whole delivery log. This cannot be undone" do
    param(:id, :string, required: true, description: "Endpoint id")
    annotations(destructiveHint: true)

    run(fn %{id: id}, state ->
      reply(Webhooks.delete_endpoint(scope(), id), state, &%{deleted: &1.id})
    end)
  end

  access "rotate_webhook_secret", scope: :write, permission: "webhooks:manage"

  tool "rotate_webhook_secret",
       "Issue a new signing secret. The old one keeps signing next to it for 24 hours. The new secret is not returned" do
    param(:id, :string, required: true, description: "Endpoint id")

    run(fn %{id: id}, state ->
      reply(Webhooks.rotate_secret(scope(), id), state, fn endpoint ->
        %{
          endpoint: JSON.endpoint(endpoint),
          note:
            "Anyone with webhooks:manage can reveal the new secret on the Webhooks settings page. They, or a service account that holds it, can also use GET /api/v1/webhook-endpoints/#{endpoint.id}/secret."
        }
      end)
    end)
  end

  access "send_test_webhook", scope: :write, permission: "webhooks:manage"

  tool "send_test_webhook",
       "Send a test event with the type's sample data to one endpoint. Returns the delivery id at once; poll get_webhook_delivery for the result" do
    param(:endpoint_id, :string, required: true, description: "Endpoint id")
    param(:type, :string, required: true, description: "Event type from list_webhook_event_types")

    run(fn %{endpoint_id: id, type: type}, state ->
      reply(
        Webhooks.send_test(scope(), id, type),
        state,
        &%{delivery_id: &1.id, status: "queued"}
      )
    end)
  end

  defp scope, do: Context.current().scope

  @doc false
  # The result of a `GoodBase.Webhooks` call as a tool result. Shared with
  # `GoodBase.Webhooks.MCP.DeliveryTools`.
  @spec reply({:ok, term()} | {:error, term()}, term(), (term() -> map())) ::
          {:ok, map(), term()}
  def reply({:ok, value}, state, fun), do: {:ok, Result.ok(fun.(value)), state}
  def reply({:error, reason}, state, _fun), do: {:ok, Result.error(message(reason)), state}

  defp message(:not_found), do: "Not found in this account."
  defp message(:unauthorized), do: "Not allowed."

  defp message(:endpoint_disabled),
    do: "The endpoint is off. Turn it on with update_webhook_endpoint first."

  defp message(:unknown_event_type), do: "Unknown event type. Call list_webhook_event_types."

  defp message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, errors} -> "#{field} #{Enum.join(errors, ", ")}" end)
  end
end
