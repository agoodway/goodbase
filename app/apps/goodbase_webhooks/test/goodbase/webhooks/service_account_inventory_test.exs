defmodule GoodBase.Webhooks.ServiceAccountInventoryTest do
  @moduledoc """
  Pins which webhook API actions and tools service accounts may use. A rule that names a
  permission accepts them by default, so a new one must say
  `service_account: false` or be added to the list here on purpose. Managing
  inbound webhooks stays with people, since it binds handlers to service
  accounts.
  """
  use ExUnit.Case, async: true

  alias GoodBase.Authorization.Rule
  alias GoodBaseWeb.ApiAccess

  setup_all do
    modules = Application.spec(:goodbase_webhooks, :modules)
    Enum.each(modules, &Code.ensure_loaded!/1)

    routes =
      for module <- modules,
          {action, %Rule{} = rule} <- ApiAccess.rules(module) || [],
          do: {{module |> Module.split() |> List.last(), action}, rule}

    tools =
      for module <- modules,
          function_exported?(module, :__mcp_access__, 0),
          {tool, scope, permission, superadmin} <- module.__mcp_access__(),
          opts = Map.get(module.__mcp_access_options__(), tool, []),
          do: {tool, Rule.new("mcp", scope, permission, [superadmin: superadmin] ++ opts)}

    %{routes: routes, tools: tools}
  end

  defp accepting(rules),
    do: for({name, rule} <- rules, Rule.accepts_service_account?(rule), do: name) |> Enum.sort()

  test "only the outbound API accepts service accounts", %{routes: routes} do
    assert length(routes) > 12

    assert accepting(routes) == [
             {"DeliveryController", :index},
             {"DeliveryController", :redeliver},
             {"DeliveryController", :show},
             {"EndpointController", :create},
             {"EndpointController", :delete},
             {"EndpointController", :index},
             {"EndpointController", :show},
             {"EndpointController", :test},
             {"EndpointController", :update},
             {"EndpointSecretController", :rotate},
             {"EndpointSecretController", :show},
             {"EventTypeController", :index}
           ]
  end

  test "only the listed tools accept service accounts", %{tools: tools} do
    assert accepting(tools) ==
             ~w(create_webhook_endpoint delete_webhook_endpoint get_webhook_delivery
                get_webhook_endpoint list_webhook_deliveries list_webhook_endpoints
                list_webhook_event_types redeliver_webhook rotate_webhook_secret
                send_test_webhook update_webhook_endpoint)
  end
end
