defmodule GoodBaseWeb.SurfaceAcceptanceTest do
  use ExUnit.Case, async: false
  import GoodBase.AccountsFixtures
  import GoodBaseWeb.MCPCase
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias GoodBase.{Authorization, Hooks, MCPEnv, MCPPluginTools, Plugins, Repo, TestEnv}
  alias GoodBaseWeb.{ConnCase, OauthFlow}

  @endpoint GoodBaseWeb.Endpoint
  @entry SurfaceFixture.Loyalty
  @compile {:no_warn_undefined, SurfaceFixture.Loyalty}
  @id "acme.loyalty"

  def services, do: []
  def call(_, _, _, _), do: :ok
  def surface_operations, do: ~w(balance adjust)

  def extensions, do: @entry.mcp_extensions()

  def surface(op, scope, ref, input) do
    send(__MODULE__, {op, ref.account_id, input})
    if op == "adjust", do: Repo.update!(Ecto.Changeset.change(scope.user, metadata: input))
    @entry.handle(op, %{"account_id" => ref.account_id}, input, nil)
  end

  setup_all do
    db = System.fetch_env!("SURFACE_DATABASE")
    assert Regex.match?(~r/^goodbase_h4_[0-9a-f]+_\d+_test_contracts$/, db)
    assert Repo.config()[:hostname] == "localhost"
    assert Repo.config()[:database] == db
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true, sandbox: false)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    path =
      System.get_env(
        "GOODBASE_SURFACE_PACKAGE",
        Path.expand("../../goodbase/test/fixtures/surfaces", __DIR__)
      )

    [{@entry, _}] = Code.compile_file("lib/loyalty.ex", path)
    :ok = :application.load({:application, :surface_fixture, [vsn: ~c"1.1.0", modules: [@entry]]})
    old = Hooks.runtime()

    record = %{
      activation: :account,
      id: @id,
      app: :surface_fixture,
      entry: @entry,
      adapter: __MODULE__,
      grants: []
    }

    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [record])
    Hooks.validate!()
    MCPEnv.put_mcp_components([MCPPluginTools])
    on_exit(fn -> :persistent_term.put(Hooks, old) end)
    :ok = GoodBase.Oauth.Provisioning.provision()

    server = start_supervised!({Bandit, plug: @endpoint, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"
    web = Path.join(System.fetch_env!("SURFACE_TMP"), "spa/clients/web")

    {_, 0} =
      System.cmd("bun", ["run", "build"],
        cd: web,
        env: [{"VITE_GOODBASE_URL", url}],
        into: IO.stream()
      )

    {:ok, url: url}
  end

  @tag timeout: 120_000
  test "one admission and generation across browser, CLI, API and MCP", %{url: url} do
    Process.register(self(), __MODULE__)
    user = user_fixture()
    a = account_fixture()
    b = account_fixture()
    for account <- [a, b], do: account_user_fixture(user, account, :owner)
    conn = ConnCase.log_in_user(build_conn(), user)
    path = "/dashboard/accounts/#{a.slug}/plugins/#{@id}"
    points = path <> "/pages/points"
    {:ok, manager, _} = live(conn, path)

    assert manager |> form("#plugin-config", capabilities: ~w(balance adjust)) |> render_submit() =~
             "Plugin saved."

    assert has_element?(manager, "a[href='#{points}']", "Points")
    assert {:error, {:live_redirect, _}} = live(conn, String.replace(points, a.slug, b.slug))
    {:ok, page, _} = live(conn, points)
    assert has_element?(page, "#plugin-page dd", "10")

    miss_plugin_broadcasts(page)

    mcp = %{account: a, token: access_token(user, a)}
    other = %{account: b, token: access_token(user, b)}
    active = names(mcp)
    inactive = names(other)

    for tool <- ~w(loyalty_balance loyalty_adjust) do
      assert tool in active
      refute tool in inactive
    end

    assert %{"generation" => old, "data" => %{"points" => 10}} = call_tool(mcp, "loyalty_balance")
    pending = call("loyalty_adjust", 1, %{"generation" => old, "points" => 30})
    assert %{"error" => %{"code" => -32_602}} = rpc(other, pending)

    clients =
      start_clients(%{
        url: url,
        a: a.slug,
        b: b.slug,
        tokens: OauthFlow.api_token_response(user),
        old: old
      })

    await_client(clients, {:data, {:eol, "rotated"}})
    page |> form("#plugin-action-0", input: %{points: "31"}) |> render_submit()
    assert_redirect(page, "/dashboard/accounts/#{a.slug}")
    assert %{"result" => %{"isError" => true}} = rpc(mcp, pending)
    refute_received {"adjust", _, _}
    assert Repo.reload!(user).metadata == user.metadata

    %{"generation" => fresh} = call_tool(mcp, "loyalty_balance")
    refute fresh == old

    assert %{"data" => %{"points" => 40}} =
             call_tool(mcp, "loyalty_adjust", %{"generation" => fresh, "points" => 40})

    {:ok, current, _} = live(conn, points)

    assert current |> form("#plugin-action-0", input: %{points: "41"}) |> render_submit() =~
             "Action completed."

    Port.command(clients, "fresh\n")
    await_client(clients, {:data, {:eol, "written"}})
    id = a.id
    for value <- 40..43, do: assert_received({"adjust", ^id, %{"points" => ^value}})
    assert Repo.reload!(user).metadata == %{"points" => 43}

    [token] =
      current
      |> element("#plugin-action-0 input[name=token]")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("value")

    assert {:ok, _} =
             Authorization.set_account_permissions(
               a,
               :custom,
               ~w(mcp:connect plugin:acme.loyalty:view)
             )

    Port.command(clients, "revoked\n")
    await_client(clients, {:exit_status, 0})
    refute has_element?(current, "#plugin-action-0")
    assert has_element?(current, "#plugin-page dd", "10")
    render_submit(current, "save", %{"token" => token, "input" => %{"points" => "53"}})
    assert_redirect(current, "/dashboard/accounts/#{a.slug}")
    refute "loyalty_adjust" in names(mcp)

    assert %{"error" => %{"code" => -32_003}} =
             rpc(mcp, call("loyalty_adjust", 2, %{"generation" => fresh, "points" => 50}))

    refute_received {"adjust", _, _}
    other_id = b.id
    refute_received {"balance", ^other_id, _}
    assert Repo.reload!(user).metadata == %{"points" => 43}
    IO.puts("SURFACES passed")
  end

  defp miss_plugin_broadcasts(page) do
    :sys.replace_state(page.pid, fn state ->
      :ok = Phoenix.PubSub.unsubscribe(GoodBase.PubSub, "goodbase:plugins")
      state
    end)
  end

  defp await_client(clients, expected) do
    assert_receive {^clients, message}, 60_000
    assert message == expected
  end

  defp rpc(mcp, body),
    do: post_mcp(build_conn(), mcp.account, mcp.token, body) |> json_response(200)

  defp names(mcp) do
    %{"result" => %{"tools" => tools}} = rpc(mcp, request(1, "tools/list"))
    Enum.map(tools, & &1["name"])
  end

  defp start_clients(params) do
    script = System.fetch_env!("SURFACE_CLIENTS")

    clients =
      Port.open({:spawn_executable, System.find_executable("node")}, [
        :binary,
        :exit_status,
        {:line, 256},
        args: [script]
      ])

    Port.command(clients, [Jason.encode!(params), "\n"])

    clients
  end
end
