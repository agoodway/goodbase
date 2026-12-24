defmodule GoodBase.Webhooks.SecretLogTest do
  # Raises the global Logger level to capture Ecto's debug query log.
  use GoodBase.DataCase, async: false

  import ExUnit.CaptureLog
  import GoodBase.AccountsFixtures
  import GoodBase.WebhooksFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.{TestEnv, Webhooks}
  alias GoodBase.Webhooks.Inbound

  setup do
    TestEnv.put_env_on_exit(:goodbase_webhooks, Inbound, handlers: [Inbound.Example])
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    :ok
  end

  defp debug_log(fun), do: capture_log([level: :debug], fun)

  test "query telemetry options do not carry the unchanged signing secret" do
    scope = Scope.for_user(superadmin_fixture())
    {:ok, endpoint} = Inbound.create_endpoint(scope, %{name: "Log", handler: "example"})
    id = make_ref()

    :telemetry.attach(
      id,
      [:goodbase, :repo, :query],
      fn _, _, meta, pid ->
        if String.starts_with?(meta.query, "UPDATE \"inbound_webhook_endpoints\"") do
          send(pid, {:options, meta.options})
        end
      end,
      self()
    )

    on_exit(fn -> :telemetry.detach(id) end)
    {:ok, _} = Inbound.update_endpoint(scope, endpoint.id, %{name: "Renamed"})
    assert_received {:options, options}
    refute inspect(options) =~ endpoint.secret
  end

  test "storing an inbound endpoint's secret logs the query without the secret" do
    scope = Scope.for_user(superadmin_fixture())

    log =
      debug_log(fn ->
        {:ok, endpoint} = Inbound.create_endpoint(scope, %{name: "Log", handler: "example"})
        {:ok, rotated} = Inbound.rotate_secret(scope, endpoint.id)
        send(self(), {:secrets, [endpoint.secret, rotated.secret]})
      end)

    assert_received {:secrets, secrets}
    for secret <- secrets, do: refute(log =~ secret)
    assert log =~ ~r/INSERT INTO "inbound_webhook_endpoints".*"\[REDACTED\]"/
    assert log =~ ~r/UPDATE "inbound_webhook_endpoints" SET "secret".*"\[REDACTED\]"/
  end

  test "storing an outbound endpoint's secret and auth value logs the queries without them" do
    scope = scope_with_permissions(account_fixture(), ["webhooks:view", "webhooks:manage"])
    auth_value = "Bearer sk-not-for-logs-0123456789"

    log =
      debug_log(fn ->
        {:ok, endpoint} =
          Webhooks.create_endpoint(scope, %{
            url: "https://93.184.215.14/hook",
            event_types: ["example:*"],
            auth_header: "authorization",
            auth_value: auth_value
          })

        {:ok, rotated} = Webhooks.rotate_secret(scope, endpoint.id)
        send(self(), {:secrets, [endpoint.secret, rotated.secret]})
      end)

    assert_received {:secrets, secrets}
    for secret <- [auth_value | secrets], do: refute(log =~ secret)
    assert log =~ ~r/INSERT INTO "webhook_endpoints".*"\[REDACTED\]"/
    assert log =~ ~r/UPDATE "webhook_endpoints" SET .*"\[REDACTED\]"/
  end
end
