Code.require_file(
  "../../../../../goodbase/test/fixtures/plugins/acme_events/fixture.exs",
  __DIR__
)

defmodule GoodBase.Webhooks.Inbound.PluginRaceTest do
  use ExUnit.Case, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.InboundWebhooksFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Hooks, Plugins, Repo, TestEnv}
  alias GoodBase.Plugins.{Host, Installation}
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.{Authority, Endpoint, Event, ProcessJob}
  alias GoodBase.Webhooks.Signature
  alias GoodBaseWeb.Webhooks.Inbound.Plug, as: Receiver

  @id "acme.events"

  defmodule Blocking do
    use GoodBase.Webhooks.Inbound.Handler, key: "blocking", name: "Blocking"

    @impl true
    def handle_event(event) do
      Repo.get!(Endpoint, event.endpoint_id)
      |> Ecto.Changeset.change(name: "Committed")
      |> Repo.update!()

      send(Process.get(:observer), :writing)

      receive do
        :commit -> :ok
      after
        5000 -> {:error, :timeout}
      end
    end
  end

  defmodule Adapter do
    @behaviour GoodBase.Plugins.Adapter
    @impl true
    def services, do: []
    @impl true
    def call(_, _, _, _), do: {:error, :forbidden}
    @impl true
    def extensions,
      do: %{inbound_webhooks: [%{id: "receive_events", handler: Blocking, version: 1}]}
  end

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    old = Hooks.runtime()

    :ok =
      :application.load(
        {:application, :acme_events, [vsn: ~c"1.0.0", modules: [AcmeEvents.Plugin]]}
      )

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(:acme_events)
    end)

    record = %{
      activation: :installation,
      id: @id,
      app: :acme_events,
      entry: AcmeEvents.Plugin,
      adapter: Adapter,
      grants: []
    }

    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [record])
    Hooks.validate!()
    entry = Plugins.catalog().activation[@id]

    source =
      Repo.insert!(%Installation{
        plugin_id: @id,
        contract_id: entry.contract_id,
        settings_version: 1,
        mode: :installation,
        status: :active,
        enabled: true,
        revision: 1,
        generation: Ecto.UUID.generate(),
        capabilities: entry.capabilities
      })

    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Repo.delete!(source) end) end)
    admin = superadmin_fixture()
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Repo.delete!(admin) end) end)
    scope = Scope.for_user(admin)
    {:ok, endpoint} = Inbound.create_endpoint(scope, %{name: "Original", handler: "blocking"})
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Repo.delete!(endpoint) end) end)
    {:ok, verified} = Authority.capture(endpoint)
    ownership = Map.put(Authority.owner(endpoint), :plugin_generation, source.generation)

    event =
      endpoint |> inbound_event_fixture() |> Ecto.Changeset.change(ownership) |> Repo.update!()

    %{scope: scope, verified: verified, event: event}
  end

  test "host disable waits for admitted writes and fences in-flight verification", ctx do
    observer = self()

    worker =
      Task.async(fn ->
        Process.put(:observer, observer)
        Sandbox.unboxed_run(Repo, fn -> ProcessJob.run(%{"ids" => [ctx.event.id]}) end)
      end)

    assert_receive :writing, 3000

    disable =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(observer, {:disabling, pid})
          Host.disable(ctx.scope, @id, 1)
        end)
      end)

    assert_receive {:disabling, pid}, 3000
    assert Task.yield(disable, 150) == nil
    assert [[[]]] = Repo.query!("SELECT pg_blocking_pids($1)", [pid]).rows
    send(worker.pid, :commit)
    assert %{"processed" => 1} = Task.await(worker)
    assert {:ok, %{enabled: false}} = Task.await(disable)
    assert Repo.get!(Endpoint, ctx.verified.id).name == "Committed"
    assert {:error, :endpoint_changed} = Inbound.record_event(ctx.verified, %{raw_body: "{}"})
    assert %{"failed" => 1} = ProcessJob.run(%{"ids" => [ctx.event.id], "manual" => true})
  end

  test "simultaneous signed duplicates on distinct connections create a single job", %{
    verified: ep
  } do
    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        for [id] <- jobs(ep), do: :ok = PgFlow.Runs.delete(Repo, id)
      end)
    end)

    {:ok, tasks} =
      Repo.transaction(fn ->
        Repo.query!("SELECT id FROM inbound_webhook_endpoints WHERE id = $1 FOR UPDATE", [
          Ecto.UUID.dump!(ep.id)
        ])

        observer = self()

        tasks =
          for _ <- 1..2 do
            Task.async(fn ->
              Sandbox.unboxed_run(Repo, fn -> post_duplicate(observer, ep) end)
            end)
          end

        assert_receive {:posting, first}, 3000
        assert_receive {:posting, second}, 3000
        refute first == second
        assert blocked?(first, 150)
        assert blocked?(second, 150)
        tasks
      end)

    assert Enum.sort(Task.await_many(tasks)) == ["accepted", "duplicate"]
    assert [_] = Repo.all_by(Event, endpoint_id: ep.id, external_id: "duplicate")
    assert [[_]] = jobs(ep)
  end

  defp post_duplicate(observer, ep) do
    [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
    send(observer, {:posting, pid})
    now = System.system_time(:second)
    signature = Signature.header([ep.secret], "duplicate", now, "{}")

    conn =
      Plug.Test.conn(:post, "/webhooks/in/#{ep.token}", "{}")
      |> Plug.Conn.assign(:raw_body, "{}")
      |> Plug.Conn.put_req_header("webhook-id", "duplicate")
      |> Plug.Conn.put_req_header("webhook-timestamp", to_string(now))
      |> Plug.Conn.put_req_header("webhook-signature", signature)
      |> Receiver.call([])

    assert conn.status == 200
    Jason.decode!(conn.resp_body)["status"]
  end

  defp jobs(ep) do
    Repo.query!(
      """
      SELECT r.run_id::text FROM pgflow.runs r JOIN inbound_webhook_events e
        ON r.input->'ids'->>0 = e.id::text
      WHERE r.flow_slug = 'webhook_inbound_process' AND e.endpoint_id = $1
      """,
      [Ecto.UUID.dump!(ep.id)]
    ).rows
  end

  defp blocked?(_, 0), do: false

  defp blocked?(pid, remaining) do
    case Repo.query!("SELECT pg_blocking_pids($1)", [pid]).rows do
      [[[]]] ->
        Process.sleep(10)
        blocked?(pid, remaining - 1)

      _ ->
        true
    end
  end
end
