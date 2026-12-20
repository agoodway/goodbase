ExUnit.start()

defmodule ConsumerTest do
  use ExUnit.Case
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Phoenix.ChannelTest, except: [connect: 2, connect: 3, push: 3]
  import GoodBase.AccountsFixtures, only: [oauth_access_token_fixture: 1]
  import GoodBase.AuthorizationFixtures
  alias GoodBase.{MCP, Plugins}
  alias GoodBase.Plugins.{Access, Administration}
  alias GoodBaseWeb.{ApiSocket, AppChannel}
  @endpoint GoodBaseWeb.Endpoint
  @id "acme.native"

  test "one account binding gates every archived surface" do
    db = URI.parse(System.fetch_env!("DATABASE_URL")).path |> String.trim_leading("/")
    assert GoodBase.Repo.query!("SELECT current_database()").rows == [[db]]
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    conn = GoodBaseWeb.ConnCase.log_in_user(build_conn(), user)
    path = "/dashboard/accounts/#{account.slug}/native"

    raw = oauth_access_token_fixture(user)

    signed_in = fn ->
      Plug.Conn.put_req_header(build_conn(), "authorization", "Bearer " <> raw)
    end

    api = fn path, method ->
      signed_in.()
      |> Plug.Conn.put_req_header("x-goodbase-account", account.slug)
      |> dispatch(@endpoint, method, path, %{})
    end

    %{"data" => %{"token" => token}} =
      signed_in.() |> post("/api/v1/socket_token") |> json_response(200)

    {:ok, socket} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => token})
    topic = "app:native:" <> account.id

    denied = fn ->
      assert redirected_to(get(conn, path)) == "/dashboard"
      assert api.("/api/v1/native", :get).status == 403
      assert {:error, _} = join(socket, topic)
      refute Enum.any?(MCP.tools(scope), &(&1.name == "native_read"))
    end

    denied.()
    catalog = Plugins.catalog()

    attrs = %{
      contract_id: catalog.activation[@id].contract_id,
      settings_version: 1,
      settings: %{"active" => true},
      secret_refs: %{},
      capabilities: ["browse"]
    }

    invalid = %{attrs | settings: %{"active" => "yes"}}
    assert {:error, %{path: _}} = Administration.enable(scope, @id, invalid, 0)
    assert {:ok, binding} = Administration.enable(scope, @id, attrs, 0)
    assert binding.settings == attrs.settings
    assert {:ok, view, _} = live(conn, path)
    assert render_click(view, "count") =~ "Count 1"
    assert json_response(api.("/api/v1/native", :get), 200)["account_id"] == account.id
    {:ok, _, joined} = subscribe_and_join(socket, topic)
    Process.unlink(joined.channel_pid)
    monitor = Process.monitor(joined.channel_pid)
    assert :ok = AppChannel.publish(topic, "changed", %{value: 1})
    assert_push("changed", %{value: 1})
    assert Enum.any?(MCP.tools(scope), &(&1.name == "native_read"))
    ctx = %MCP.Context{scope: scope, oauth_scopes: ["mcp:read"]}
    {:ok, state} = MCP.CompositeServer.init({MCP.server(), [AcmeNative.Tools]})

    request = %Arbor.MCP.Server.RequestContext{
      method: "tools/call",
      request_id: 1,
      request?: true,
      era: :legacy,
      application_context: ctx
    }

    invoke = fn ->
      Arbor.MCP.Server.Context.with_context(request, fn ->
        MCP.CompositeServer.handle_call_tool("native_read", %{}, state)
      end)
    end

    assert {:ok, _, _} = invoke.()
    row = Enum.find(catalog.by_id[@id].registrations, &(&1.kind == :navigation))
    {:ok, ref} = Access.authorize(scope, row, "plugins:view")
    assert AcmeNative.Worker.run(ref) == :done
    assert {:ok, _} = Administration.disable(scope, @id, binding.revision)
    assert_receive {:DOWN, ^monitor, _, _, _}, 2000
    assert_redirect(view, "/dashboard", 2000)
    assert {:error, _, _} = invoke.()
    assert {:error, _} = AcmeNative.Worker.run(ref)
    denied.()
  end
end
