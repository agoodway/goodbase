defmodule GoodBaseWeb.ServiceAccountPluginTest do
  @moduledoc "One sample plugin called by a service account over MCP and the JSON API."
  # Not async: the plugin catalog and the MCP server are global.
  use GoodBaseWeb.MCPCase, async: false

  alias GoodBase.{Hooks, MCPEnv, Plugins, Repo, TestEnv}

  @id "sample.service"
  @prefix "/api/v1/sample-service"

  defmodule Tools do
    use GoodBase.MCP.Tools
    alias GoodBase.MCP.Result

    access("sample_read", scope: :read, permission: "files:view")
    access("sample_write", scope: :write, permission: "files:upload")
    access("sample_people", scope: :read, permission: "files:view", service_account: false)

    tool "sample_read", "Read" do
      run(fn _, state -> {:ok, Result.ok(%{ok: true}), state} end)
    end

    tool "sample_write", "Write" do
      run(fn _, state -> {:ok, Result.ok(%{ok: true}), state} end)
    end

    tool "sample_people", "Read, people only" do
      run(fn _, state -> {:ok, Result.ok(%{ok: true}), state} end)
    end
  end

  defmodule Open do
    use GoodBase.MCP.Tools
    alias GoodBase.MCP.Result

    access("sample_open", scope: :read, permission: nil, service_account: true)

    tool "sample_open", "Open to members" do
      run(fn _, state -> {:ok, Result.ok(%{ok: true}), state} end)
    end
  end

  defmodule Controller do
    use GoodBaseWeb, :controller
    use OpenApiSpex.ControllerSpecs
    use GoodBaseWeb.ApiAccess

    access(:read, scope: :read, permission: "files:view")
    access(:write, scope: :write, permission: "files:upload")
    access(:people, scope: :read, permission: "files:view", service_account: false)
    access(:open, scope: :read, permission: nil, service_account: true)

    operation(:read, operation_id: "sampleRead", responses: [ok: "Result"])
    operation(:write, operation_id: "sampleWrite", responses: [ok: "Result"])
    operation(:people, operation_id: "samplePeople", responses: [ok: "Result"])
    operation(:open, operation_id: "sampleOpen", responses: [ok: "Result"])

    plug :before_action

    defp before_action(conn, _) do
      if fun = Process.get(:before_action), do: fun.()
      conn
    end

    def read(conn, _), do: json(conn, %{ok: true})

    def write(conn, _) do
      if fun = Process.get(:during_write), do: fun.()
      json(conn, %{ok: true})
    end

    def people(conn, _), do: json(conn, %{ok: true})
    def open(conn, _), do: json(conn, %{ok: true})
  end

  defmodule Api do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []

    scope "/api/v1/sample-service" do
      pipe_through :api_authenticated
      get "/read", Controller, :read
      post "/write", Controller, :write
      get "/people", Controller, :people
      get "/open", Controller, :open
    end
  end

  def manifest do
    %{
      "format" => 1,
      "id" => @id,
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  def handle(_, _, _, _), do: :ok

  def registrations do
    for {kind, key, options} <- [
          {:mcp_component, "tools", %{module: Tools}},
          {:mcp_component, "open", %{module: Open, policy: "access"}},
          {:api_router, "api", %{module: Api, prefix: @prefix, policy: :actions}}
        ],
        do: %{kind: kind, key: key, capability: key, owns: true, options: options}
  end

  setup do
    # Exit callbacks run in reverse, so these two refresh the MCP server and the
    # reconciler after the plugin is gone again.
    MCPEnv.put_mcp_servers([])
    on_exit(&Plugins.Reconciler.repair/0)
    old = Hooks.runtime()

    :ok =
      :application.load(
        {:application, :service_plugin_fixture,
         [vsn: ~c"1.0.0", modules: [__MODULE__, Tools, Open, Api]]}
      )

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(:service_plugin_fixture)
    end)

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [
        %{
          id: @id,
          app: :service_plugin_fixture,
          entry: __MODULE__,
          grants: [],
          activation: :installation,
          allowed_kinds: [:mcp_component, :api_router],
          registration_policies: %{
            {:mcp_component, "open", "access"} => %{"sample_open" => {:member, :read}},
            {:api_router, "api", :actions} => %{
              {Controller, :read} => {"api:read", "files:view"},
              {Controller, :write} => {"api:write", "files:upload"},
              {Controller, :people} => {"api:read", "files:view"},
              {Controller, :open} => {"api:read", :membership}
            }
          }
        }
      ],
      registration_validators:
        Application.fetch_env!(:goodbase, Plugins)[:registration_validators]
    )

    Hooks.validate!()
    assert {:ok, %{@id => :active}} = Plugins.Host.sync()
    MCPEnv.put_mcp_servers([])

    %{account: account_fixture()}
  end

  defp mcp(account, token, name) do
    case build_conn() |> post_mcp(account, token, call(name, 1)) |> json_response(200) do
      %{"result" => %{"structuredContent" => %{"ok" => true}}} -> :ok
      %{"error" => %{"code" => -32_003, "message" => message}} -> message
    end
  end

  defp http(token, method, path, headers \\ []) do
    conn = put_req_header(build_conn(), "authorization", "Bearer " <> token)

    conn =
      Enum.reduce(headers, conn, fn {key, value}, conn -> put_req_header(conn, key, value) end)

    dispatch(conn, @endpoint, method, @prefix <> path).status
  end

  defp listed(account, token) do
    build_conn()
    |> post_mcp(account, token, request(1, "tools/list"))
    |> json_response(200)
    |> get_in(["result", "tools"])
    |> Enum.map(& &1["name"])
    |> Enum.filter(&String.starts_with?(&1, "sample_"))
    |> Enum.sort()
  end

  test "a service account uses what its permissions cover", %{account: account} do
    service = service_account_fixture(account, permissions: ["files:view", "files:upload"])
    token = service_account_api_key_fixture(service)

    assert listed(account, token) == ~w(sample_read sample_write)
    assert mcp(account, token, "sample_read") == :ok
    assert mcp(account, token, "sample_write") == :ok
    assert http(token, :get, "/read") == 200
    assert http(token, :post, "/write") == 200
  end

  test "a missing permission is refused", %{account: account} do
    token = service_account_api_key_fixture(account, permissions: ["files:view"])

    assert listed(account, token) == ["sample_read"]
    assert mcp(account, token, "sample_write") == "Missing permission: files:upload"
    assert http(token, :post, "/write") == 403
  end

  test "service_account: false and no permission stay for people", %{account: account} do
    token = service_account_api_key_fixture(account, permissions: ["files:view"])

    assert mcp(account, token, "sample_people") == "Missing permission: service account access"
    assert http(token, :get, "/people") == 403
    assert mcp(account, token, "sample_open") == "Missing permission: service account access"
    assert http(token, :get, "/open") == 403

    user = user_fixture()
    account_user_fixture(user, account, :owner)
    mcp_token = access_token(user, account)
    api_token = oauth_access_token_fixture(user, scopes: ["api:read"])
    header = [{"x-goodbase-account", account.slug}]

    assert listed(account, mcp_token) == ~w(sample_open sample_people sample_read sample_write)

    for {name, path} <- [{"sample_people", "/people"}, {"sample_open", "/open"}] do
      assert mcp(account, mcp_token, name) == :ok
      assert http(api_token, :get, path, header) == 200
    end
  end

  test "a revoked key stops working on both", %{account: account} do
    service = service_account_fixture(account, permissions: ["files:view"])
    {credential, token} = service_account_credential_fixture(service)
    assert mcp(account, token, "sample_read") == :ok
    assert http(token, :get, "/read") == 200

    credential
    |> Ecto.Changeset.change(status: :revoked, revoked_at: DateTime.utc_now())
    |> Repo.update!()

    assert post_mcp(build_conn(), account, token, call("sample_read", 1)).status == 401
    assert http(token, :get, "/read") == 401
  end

  describe "a database failure after the route's access was granted" do
    setup %{account: account} do
      user = user_fixture()
      account_user_fixture(user, account, :owner)
      token = oauth_access_token_fixture(user, scopes: ["api:read", "api:write"])
      %{token: token, header: [{"x-goodbase-account", account.slug}]}
    end

    for {method, path, table} <- [{:get, "/open", "account_users"}, {:post, "/write", "accounts"}] do
      test "answers 503 when #{method} #{path} is checked again", c do
        assert http(c.token, unquote(method), unquote(path), c.header) == 200
        Process.put(:during_write, fn -> send(self(), :written) end)

        Process.put(:before_action, fn ->
          Repo.query!("CREATE TEMP TABLE #{unquote(table)} ()")
          Repo.query!("DISCARD PLANS")
        end)

        assert http(c.token, unquote(method), unquote(path), c.header) == 503
        refute_received :written
      end
    end

    test "is not blamed on authorization when the action itself fails", c do
      Process.put(:during_write, fn -> Repo.query!("SELECT 1/0") end)

      assert_raise Postgrex.Error, ~r/division by zero/, fn ->
        http(c.token, :post, "/write", c.header)
      end
    end
  end
end
