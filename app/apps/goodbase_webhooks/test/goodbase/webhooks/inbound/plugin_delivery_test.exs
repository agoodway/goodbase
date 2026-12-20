Code.require_file(
  "../../../../../goodbase/test/fixtures/plugins/acme_events/fixture.exs",
  __DIR__
)

defmodule GoodBase.Webhooks.Inbound.PluginDeliveryTest do
  use GoodBaseWeb.ConnCase, async: false
  import Ecto.Query
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Hooks
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Activation, Administration, Host}
  alias GoodBase.Repo
  alias GoodBase.TestEnv
  alias GoodBase.Webhooks.{Inbound, Signature}
  alias GoodBase.Webhooks.Inbound.{Endpoint, Event, ProcessJob}
  alias GoodBase.WebhooksWebCase
  alias GoodBaseWeb.Webhooks.Inbound.Api.JSON, as: Presentation

  @id "acme.events"
  @cap "receive_events"
  @handler "acme_events"
  @body ~s|{"id":"one", "type":"item.created"}|

  defmodule RetryHandler do
    use GoodBase.Webhooks.Inbound.Handler, key: "acme_events", name: "Retry", scope: :account

    @impl true
    defdelegate extract_metadata(conn, payload), to: AcmeEvents.Receipt

    @impl true
    def handle_event(event) do
      :ok = AcmeEvents.Receipt.handle_event(%{event | event_type: "item.created"})
      send(self(), {:handled, event.id})
      if event.event_type == "raise", do: raise("private transient")
      {:error, "private transient"}
    end
  end

  defmodule RetryAdapter do
    @behaviour GoodBase.Plugins.Adapter
    @impl true
    defdelegate services(), to: Shop.EventsAdapter
    @impl true
    defdelegate call(a, b, c, d), to: Shop.EventsAdapter
    @impl true
    def extensions,
      do: %{inbound_webhooks: [%{id: "receive_events", handler: RetryHandler, version: 1}]}
  end

  setup_all do
    :ok =
      :application.load(
        {:application, :acme_events, [vsn: ~c"1.0.0", modules: [AcmeEvents.Plugin]]}
      )

    on_exit(fn -> Application.unload(:acme_events) end)
  end

  setup do
    old = Hooks.runtime()

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Plugins.Reconciler.repair()
    end)

    TestEnv.put_env_on_exit(:goodbase, Plugins, [])

    TestEnv.put_env_on_exit(
      :goodbase_web,
      :webhook_receiver_plug,
      GoodBaseWeb.Webhooks.Inbound.Plug
    )

    Repo.query!(
      "CREATE TEMP TABLE acme_receipts (namespace text, external_id text, PRIMARY KEY(namespace, external_id)) ON COMMIT DROP"
    )

    %{admin: Scope.for_user(superadmin_fixture()), owner: owner()}
  end

  defp owner do
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    account_scope_fixture(user, account)
  end

  defp admit(mode, adapter) do
    record = %{
      activation: mode,
      id: @id,
      app: :acme_events,
      entry: AcmeEvents.Plugin,
      adapter: adapter,
      grants: []
    }

    Application.put_env(:goodbase, Plugins, admitted: [record])
    Hooks.validate!()
    Plugins.catalog().activation[@id].contract_id
  end

  defp config(contract),
    do: %{
      contract_id: contract,
      capabilities: [@cap],
      settings_version: 1,
      settings: %{},
      secret_refs: %{}
    }

  defp create(scope) do
    assert {:ok, endpoint} =
             Inbound.create_account_endpoint(scope, %{
               "name" => "Synthetic",
               "handler" => @handler
             })

    assert %{plugin_id: @id, availability: "available"} = Presentation.endpoint(endpoint)
    endpoint
  end

  defp deliver(ep, opts \\ []) do
    body = Keyword.get(opts, :body, @body)
    id = Keyword.get(opts, :id, "one")
    ts = Keyword.get(opts, :time, System.system_time(:second))
    signed = Keyword.get(opts, :signed, body)
    conn = put_req_header(build_conn(), "content-type", "application/json")

    conn =
      if ep.auth_type == :custom do
        put_req_header(
          conn,
          "x-acme-signature",
          Base.encode64(:crypto.mac(:hmac, :sha256, ep.secret, signed))
        )
      else
        conn
        |> put_req_header("webhook-id", id)
        |> put_req_header("webhook-timestamp", to_string(ts))
        |> put_req_header("webhook-signature", Signature.header([ep.secret], id, ts, signed))
      end

    post(conn, "/webhooks/in/#{ep.token}", body)
  end

  defp process(ep) do
    %{"id" => id} = json_response(deliver(ep), 200)
    ProcessJob.run(%{"ids" => [id]})
    assert Repo.get!(Event, id).status == :processed
    id
  end

  test "installation reaches existing and future accounts and an independent global receiver",
       %{admin: admin, owner: owner} do
    contract = admit(:installation, Shop.DualAdapter)
    assert {:ok, _} = Host.sync()
    assert {:ok, ref} = Activation.resolve(:installation, @id, @cap)
    assert {:ok, _} = Host.sync()
    assert {:ok, _} = Activation.check(ref, @cap)
    future = owner()
    assert {:ok, []} = Administration.list(owner)
    assert {:error, _} = Activation.enable(owner, @id, config(contract), 0)

    assert {:ok, global} =
             Inbound.create_endpoint(admin, %{"handler" => @handler, "name" => "Global"})

    for ep <- [global, create(owner), create(future)], do: process(ep)

    assert Repo.query!("SELECT namespace FROM acme_receipts ORDER BY namespace").rows ==
             Enum.sort([
               ["installation"],
               ["account/" <> owner.account.id],
               ["account/" <> future.account.id]
             ])
  end

  for mode <- [:account, :managed] do
    test "#{mode} assignment fences pending work and replay after reactivation", %{
      admin: admin,
      owner: owner
    } do
      exercise_assignment(unquote(mode), admin, owner)
    end
  end

  defp exercise_assignment(mode, admin, owner) do
    attrs = config(admit(mode, Shop.EventsAdapter))
    assert {:ok, _} = Host.sync()
    other = owner()
    assert {:error, _} = Activation.resolve({:account, other.account.id}, @id, @cap)

    enable = fn rev ->
      if mode == :managed,
        do: Host.assign(admin, owner.account.id, @id, attrs, rev),
        else: Activation.enable(owner, @id, attrs, rev)
    end

    assert {:ok, _} = enable.(0)
    ep = create(owner)
    assert {:ok, handlers} = Inbound.list_account_handlers(other)
    refute Enum.any?(handlers, &(&1.key == @handler))

    assert {:error, _} =
             Inbound.create_account_endpoint(other, %{"name" => "Other", "handler" => @handler})

    %{"id" => id} = json_response(deliver(ep), 200)
    # The sandbox wraps separate requests in the same outer transaction.
    Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")

    if mode == :managed do
      assert {:error, _} = Administration.get(owner, @id)
      assert {:ok, _} = Host.revoke(admin, owner.account.id, @id, 1)
    else
      assert {:ok, row} = Administration.get(owner, @id)
      assert %{endpoints: 1, pending_events: 1} = row.diagnostics.impact.inbound_webhooks
      assert {:ok, _} = Activation.disable(owner, @id, 1)
    end

    assert deliver(ep).status == 404
    assert {:ok, _} = enable.(2)
    assert {:error, _} = Inbound.replay_account_event(owner, id)
    ProcessJob.run(%{"ids" => [id]})
    assert Repo.get!(Event, id).status == :failed
    assert Repo.query!("SELECT * FROM acme_receipts").rows == []
    assert deliver(ep, id: "two", body: String.replace(@body, "one", "two")).status == 200
  end

  test "an unavailable queue rolls back intake and asks for a retry", %{owner: owner} do
    admit(:installation, Shop.DualAdapter)
    assert {:ok, _} = Host.sync()
    endpoint = create(owner)

    key = {PgFlow, :repo}
    previous = :persistent_term.get(key, :absent)
    TestEnv.put_env_on_exit(:pgflow, :repo, nil)

    try do
      :persistent_term.erase(key)
      response = deliver(endpoint)
      assert response.status == 503
      assert get_resp_header(response, "retry-after") == ["1"]
      refute Repo.get_by(Event, endpoint_id: endpoint.id)
      refute Repo.reload!(endpoint).last_received_at
    after
      if previous != :absent, do: :persistent_term.put(key, previous)
    end
  end

  test "exact signed bytes, timestamps, rotation and duplicate delivery", %{admin: admin} do
    admit(:installation, Shop.GlobalAdapter)
    assert {:ok, _} = Host.sync()

    assert {:ok, ep} =
             Inbound.create_endpoint(admin, %{"name" => "Global", "handler" => @handler})

    assert deliver(ep, signed: @body <> " ").status == 401
    assert deliver(ep, time: System.system_time(:second) - 600).status == 401
    assert deliver(ep, body: ~s|{"id":" ","type":"item.created"}|).status == 400
    assert Repo.aggregate(Event, :count) == 0
    assert {:ok, _} = Inbound.rotate_secret(admin, ep.id)
    results = 1..2 |> Task.async_stream(fn _ -> json_response(deliver(ep), 200)["status"] end)
    assert Enum.sort(Enum.to_list(results)) == [ok: "accepted", ok: "duplicate"]
    assert Repo.aggregate(Event, :count) == 1

    assert Repo.aggregate(
             from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
             :count
           ) == 1

    Repo.get!(Endpoint, ep.id)
    |> Ecto.Changeset.change(previous_secret_expires_at: DateTime.add(DateTime.utc_now(), -1))
    |> Repo.update!()

    assert deliver(ep).status == 401
  end

  test "custom credentials are removed and receipts survive replay and multiple endpoints", %{
    owner: owner
  } do
    admit(:installation, Shop.CustomAdapter)
    assert {:ok, _} = Host.sync()
    ep = create(owner)
    assert deliver(ep, signed: "bad").status == 401
    id = process(ep)
    refute Map.has_key?(Repo.get!(Event, id).headers, "x-acme-signature")
    assert {:ok, _} = Inbound.replay_account_event(owner, id)
    ProcessJob.run(%{"ids" => [id], "manual" => true})
    process(create(owner))
    assert Repo.query!("SELECT * FROM acme_receipts").num_rows == 1
  end

  test "list rendering checks a repeated binding once and distinguishes stale generations", %{
    owner: owner
  } do
    admit(:installation, Shop.EventsAdapter)
    assert {:ok, _} = Host.sync()
    ep = create(owner)
    %{"id" => id} = json_response(deliver(ep), 200)
    event = Repo.get!(Event, id)
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:goodbase, :repo, :query],
        &__MODULE__.render_query/4,
        {self(), handler}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    for {row, render} <- [{ep, &Presentation.endpoints/1}, {event, &Presentation.events/1}] do
      assert [%{availability: "available"}] = render.([row])
      single = query_count(handler)
      Task.async(fn -> Repo.query!("SELECT 2") end) |> Task.await()
      assert single > 0
      rows = for _ <- 1..20, do: %{row | id: Ecto.UUID.generate()}
      assert Enum.map(render.(rows), & &1.id) == Enum.map(rows, & &1.id)
      assert query_count(handler) == single
    end

    stale = %{event | id: Ecto.UUID.generate(), plugin_generation: Ecto.UUID.generate()}

    assert [%{availability: "stale_binding"}, %{availability: "available"}] =
             Presentation.events([stale, event])
  end

  def render_query(_, _, _, {owner, handler}) do
    if self() == owner, do: send(owner, handler)
  end

  defp query_count(handler) do
    receive do
      ^handler -> 1 + query_count(handler)
    after
      0 -> 0
    end
  end

  test "a plugin cannot adopt queued host events with its handler key", %{owner: owner} do
    admit(:installation, RetryAdapter)
    assert {:ok, _} = Host.sync()

    event =
      GoodBase.InboundWebhooksFixtures.inbound_event_fixture(create(owner), external_id: "host")

    assert is_nil(event.plugin_id)
    assert %{"failed" => 1} = ProcessJob.run(%{"ids" => [event.id]})
    assert %{status: :failed, last_error: ":stale_binding"} = Repo.reload!(event)
    refute_received {:handled, _}
    assert Repo.query!("SELECT * FROM acme_receipts").rows == []
  end

  for failure <- ["return", "raise"] do
    test "transient #{failure} rolls back and retries only with current authority", %{
      owner: owner
    } do
      attrs = config(admit(:account, RetryAdapter))
      assert {:ok, _} = Host.sync()
      assert {:ok, _} = Activation.enable(owner, @id, attrs, 0)
      ep = create(owner)
      body = Jason.encode!(%{id: "one", type: unquote(failure)})
      %{"id" => id} = json_response(deliver(ep, body: body), 200)

      assert {:ok, %{"retrying" => 1}} =
               Repo.transaction(fn -> ProcessJob.run(%{"ids" => [id]}) end)

      assert_received {:handled, ^id}
      assert Repo.query!("SELECT * FROM acme_receipts").rows == []
      event = Repo.get!(Event, id) |> Repo.preload(:attempts)

      assert %{
               status: :pending,
               attempt_count: 1,
               last_error: ":handler_failed",
               attempts: [%{outcome: :failed, error: ":handler_failed"}]
             } = event

      assert DateTime.after?(event.next_attempt_at, DateTime.utc_now())

      Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
      assert {:ok, _} = Activation.disable(owner, @id, 1)
      Repo.update!(Ecto.Changeset.change(event, next_attempt_at: DateTime.utc_now()))
      assert %{"failed" => 1} = ProcessJob.run(%{"ids" => [id]})

      assert %{
               status: :failed,
               attempt_count: 2,
               last_error: ":stale_binding",
               next_attempt_at: nil
             } = Repo.reload!(event)

      refute_received {:handled, ^id}
    end
  end

  test "failed local effects roll back and redact the callback error", %{owner: owner} do
    admit(:installation, Shop.EventsAdapter)
    assert {:ok, _} = Host.sync()
    ep = create(owner)
    %{"id" => id} = json_response(deliver(ep, body: ~s|{"id":"one","type":"item.failed"}|), 200)
    ProcessJob.run(%{"ids" => [id]})
    assert Repo.query!("SELECT * FROM acme_receipts").num_rows == 0
    assert %{status: :failed} = event = Repo.get!(Event, id) |> Repo.preload(:attempts)
    refute inspect(event.attempts) =~ "private detail"
  end

  test "a webhook manager sees availability independently of plugin permissions", %{
    owner: owner,
    admin: admin
  } do
    WebhooksWebCase.put_routers()
    admit(:managed, Shop.DualAdapter)
    assert {:ok, _} = Host.sync()
    attrs = config(Plugins.catalog().activation[@id].contract_id)
    assert {:ok, _} = Host.assign(admin, owner.account.id, @id, attrs, 0)

    member =
      WebhooksWebCase.member_token(
        owner.account,
        ~w(inbound_webhooks:view inbound_webhooks:manage),
        ~w(api:read api:write)
      )

    api = WebhooksWebCase.api(build_conn(), member)
    path = "/api/v1/inbound-webhooks/endpoints"
    params = %{"name" => "Managed", "handler" => @handler}
    assert post(api, path, Map.put(params, "plugin_id", "forged")).status == 422

    assert %{"data" => %{"id" => id, "plugin_id" => @id, "availability" => "available"}} =
             post(api, path, params) |> json_response(201)

    Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
    assert {:ok, _} = Host.revoke(admin, owner.account.id, @id, 1)

    assert %{"data" => %{"availability" => "stale_binding"}} =
             get(api, path <> "/" <> id) |> json_response(200)

    assert post(api, path, params).status == 422

    {:ok, view, html} =
      live(
        log_in_user(build_conn(), owner.user),
        "/dashboard/accounts/#{owner.account.slug}/webhooks/inbound/#{id}"
      )

    assert html =~ @id
    assert has_element?(view, "#account-inbound-ineligible-handler-notice")
    assert has_element?(view, "#account-inbound-disable")
  end

  test "account suspension pauses intake and retries without changing global authority", %{
    owner: owner,
    admin: admin
  } do
    admit(:installation, Shop.DualAdapter)
    assert {:ok, _} = Host.sync()
    ep = create(owner)
    %{"id" => id} = json_response(deliver(ep), 200)
    Repo.update!(Ecto.Changeset.change(owner.account, status: :suspended))
    retry = deliver(ep)
    assert retry.status == 503
    assert ["1"] = get_resp_header(retry, "retry-after")
    ProcessJob.run(%{"ids" => [id]})
    assert %{status: :pending, attempt_count: 1} = Repo.get!(Event, id)
    assert Repo.query!("SELECT * FROM acme_receipts").num_rows == 0

    assert {:ok, global} =
             Inbound.create_endpoint(admin, %{"handler" => @handler, "name" => "Global"})

    process(global)
    assert [["installation", "one"]] = Repo.query!("SELECT * FROM acme_receipts").rows
  end

  test "a replay queued before reconfiguration cannot run after approval returns", %{admin: admin} do
    attrs = config(admit(:installation, Shop.GlobalAdapter))
    assert {:ok, _} = Host.sync()

    assert {:ok, ep} =
             Inbound.create_endpoint(admin, %{"handler" => @handler, "name" => "Global"})

    id = process(ep)
    assert {:ok, _} = Inbound.replay_event(admin, id)
    assert {:ok, _} = Host.configure(admin, @id, %{attrs | capabilities: []}, 1)
    assert deliver(ep).status == 404
    assert {:ok, _} = Host.configure(admin, @id, attrs, 2)
    assert %{"failed" => 1} = ProcessJob.run(%{"ids" => [id], "manual" => true})
    assert {:error, :handler_ineligible} = Inbound.replay_event(admin, id)
    assert {:ok, _} = Inbound.reveal_secret(admin, ep.id)

    %{"id" => ignored} =
      json_response(deliver(ep, id: "two", body: ~s|{"id":"two","type":"unknown"}|), 200)

    assert %{"ignored" => 1} = ProcessJob.run(%{"ids" => [ignored]})
  end
end
