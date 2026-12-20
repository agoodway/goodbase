Code.require_file("../../../../../../goodbase/test/fixtures/plugins/configuration.exs", __DIR__)

defmodule GoodBaseWeb.Api.V1.PluginControllerTest do
  use GoodBaseWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  alias GoodBase.{Authorization, Hooks, Plugins, Repo, TestEnv}
  alias GoodBase.Oauth.Provisioning
  alias GoodBase.Plugins.{Activation, Administration, Binding, Installed}
  alias GoodBaseWeb.{ApiSpec, OauthFlow}
  alias GoodBaseWeb.Schemas.Plugins, as: PluginSchemas

  @id "acme.loyalty"
  @entry SurfaceFixture.Loyalty
  @compile {:no_warn_undefined, SurfaceFixture.Loyalty}
  @list "/api/v1/plugins"
  @read "#{@list}/#{@id}/reads/balance"
  @run "#{@list}/#{@id}/actions/adjust"
  @inventory "/api/v1/plugin-management"
  @detail "#{@inventory}/#{@id}"

  def services, do: []
  def call(_, _, _, _), do: :ok
  def surface_operations, do: ~w(balance adjust lookup)

  def extensions do
    %{surfaces: [read, write]} = @entry.extensions()

    lookup =
      read
      |> Map.drop(~w(page tool))
      |> Map.merge(%{
        "id" => "lookup",
        "channels" => ["api"],
        "input" => %{"count" => "integer", "active" => "boolean", "name" => "string"}
      })

    %{surfaces: [read, write, lookup]}
  end

  def surface(op, _, binding, input) do
    send(self(), {:called, op, binding.account_id, input})

    case {op, input} do
      {"lookup", _} -> {:ok, %{"points" => input["count"]}}
      {"adjust", %{"points" => -1}} -> raise "private sentinel"
      {"adjust", %{"points" => -2}} -> {:error, :unavailable}
      _ -> @entry.handle(op, %{}, input, nil)
    end
  end

  setup_all do
    path =
      Path.expand("../../../../../../goodbase/test/fixtures/surfaces", __DIR__)

    Code.compile_file(
      "lib/loyalty.ex",
      System.get_env("GOODBASE_SURFACE_PACKAGE", path)
    )

    :ok =
      :application.load({:application, :api_surface_fixture, [vsn: ~c"1.1.0", modules: [@entry]]})

    on_exit(fn ->
      Application.unload(:api_surface_fixture)
      :code.purge(@entry)
      :code.delete(@entry)
    end)

    old = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, old) end)

    plugin = %{
      id: @id,
      app: :api_surface_fixture,
      entry: @entry,
      adapter: __MODULE__,
      grants: [],
      activation: :account
    }

    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [plugin])
    Hooks.validate!()
  end

  setup do
    on_exit(fn -> Plugins.Reconciler.repair() end)
    %{account: account, user: user} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)

    attrs = %{
      contract_id: Plugins.catalog().activation[@id].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: ~w(balance adjust lookup)
    }

    %{scope: scope, attrs: attrs, member: member(scope)}
  end

  defp member(scope, scopes \\ ~w(api:read api:write)) do
    scope.user
    |> oauth_access_token_fixture(scopes: scopes)
    |> bearer()
    |> put_req_header("x-goodbase-account", scope.account.slug)
  end

  defp bearer(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)

  defp oauth(scope, opts \\ []) do
    :ok = Provisioning.provision()

    scope.user
    |> OauthFlow.api_access_token(opts)
    |> bearer()
    |> put_req_header("x-goodbase-account", scope.account.slug)
  end

  defp enable(ctx) do
    {:ok, row} = Administration.enable(ctx.scope, @id, ctx.attrs, 0)
    row.generation
  end

  defp action(g, points \\ 3), do: %{generation: g, input: %{points: points}}

  test "transport scopes, account headers and people-only access",
       %{member: member, scope: scope} = ctx do
    g = enable(ctx)
    assert json_response(get(build_conn(), @list), 401)

    assert json_response(get(delete_req_header(member, "x-goodbase-account"), @list), 400)

    service = scope.account |> service_account_api_key_fixture() |> bearer()
    {_key, admin_token} = admin_api_key_fixture(cross_account: true)

    admin =
      admin_token |> bearer() |> put_req_header("x-goodbase-account", scope.account.slug)

    for conn <- [service, admin] do
      assert json_response(get(conn, @list), 403)
      assert json_response(get(conn, @read), 403)
      assert json_response(post(conn, @run, action(g)), 403)
      assert json_response(get(conn, @inventory), 403)
      assert json_response(get(conn, @detail), 403)
      assert json_response(patch(conn, @detail, %{revision: 1, change: "disable"}), 403)
    end

    assert %{"data" => [%{"actions" => [], "pages" => [%{"actions" => []}]}]} =
             json_response(get(member(scope, ["api:read"]), @list), 200)

    assert json_response(post(member(scope, ["api:read"]), @run, action(g)), 403)
    write = member(scope, ["api:write"])
    assert json_response(get(write, @read), 403)

    assert %{"data" => %{"points" => 3}, "generation" => ^g} =
             json_response(post(write, @run, action(g)), 200)

    assert_received {:called, "adjust", _, %{"points" => 3}}
    refute_received {:called, _, _, _}
  end

  test "discovery filters every action and operation after permission revocation",
       %{scope: scope, member: member} = ctx do
    g = enable(ctx)
    conn = get(member, @list)
    assert {:ok, _} = OpenApiSpex.cast_value(json_response(conn, 200), PluginSchemas.discovery())
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]

    assert %{
             "data" => [
               %{"generation" => ^g, "pages" => [%{"actions" => ["adjust"]}], "operations" => ops}
             ]
           } = json_response(conn, 200)

    assert Enum.any?(ops, &match?(%{"id" => "adjust", "input" => %{"points" => "integer"}}, &1))

    assert %{"generation" => ^g, "data" => %{"points" => 10}} =
             json_response(get(member, @read), 200)

    assert_received {:called, "balance", _, %{}}

    {:ok, _} =
      Authorization.set_account_permissions(
        scope.account,
        :custom,
        ~w(plugin:acme.loyalty:view)
      )

    assert %{"data" => [%{"actions" => [], "pages" => [%{"actions" => []}]}]} =
             json_response(get(member, @list), 200)

    assert json_response(post(member, @run, action(g)), 403)

    {:ok, _} =
      Authorization.set_account_permissions(
        scope.account,
        :custom,
        ~w(plugins:manage plugins:view)
      )

    assert %{"data" => []} = json_response(get(member, @list), 200)
    assert json_response(get(member, @read), 403)
    assert json_response(post(member, @run, action(g)), 403)
    refute_received {:called, _, _, _}
  end

  test "copied paths and generations stay in their account", ctx do
    g = enable(ctx)
    %{account: account, user: user} = member_with_template_role("owner")
    other = member(account_scope_fixture(user, account))
    assert %{"data" => []} = json_response(get(other, @list), 200)
    assert json_response(get(other, @read), 404)
    assert json_response(post(other, @run, action(g)), 404)
    assert json_response(get(ctx.member, "#{@list}/#{@id}/reads/adjust"), 404)
    assert json_response(post(ctx.member, "#{@list}/#{@id}/actions/balance", action(g)), 404)
    refute_received {:called, _, _, _}
  end

  test "casts only declared scalar query fields and rejects forged envelopes",
       %{member: member} = ctx do
    g = enable(ctx)
    lookup = "#{@list}/#{@id}/reads/lookup"
    assert json_response(get(member, lookup <> "?count=5&active=false&name=123"), 200)
    assert_received {:called, "lookup", _, %{"count" => 5, "active" => false, "name" => "123"}}

    for query <- ["?id=other", "?scope[x]=y", "?account_id=fake"] do
      assert json_response(get(member, @read <> query), 422)
    end

    for body <- [
          %{input: %{}},
          action(g, "1"),
          action(g, 9_007_199_254_740_992),
          Map.put(action(g), :operation, "balance"),
          %{generation: g, input: %{points: 3, account_id: "fake"}}
        ] do
      assert json_response(post(member, @run <> "?generation=#{g}", body), 422)
    end

    refute_received {:called, _, _, _}
  end

  def authorize(_, _, %{channel: :api, plugin_id: @id}), do: {:deny, :plan_limit_exceeded}
  def authorize(_, _, _), do: :continue

  test "custom resource denials are forbidden without leaking the policy reason", ctx do
    g = enable(ctx)
    TestEnv.put_env_on_exit(:goodbase, :extra_authorization_policies, plugin_api: __MODULE__)
    assert %{"data" => []} = json_response(get(ctx.member, @list), 200)

    for response <- [get(ctx.member, @read), post(ctx.member, @run, action(g))] do
      assert json_response(response, 403)
      refute response.resp_body =~ "plan_limit"
    end

    refute_received {:called, _, _, _}
  end

  test "callback and dependency errors are sanitized", ctx do
    g = enable(ctx)

    for {points, status} <- [{-1, 500}, {-2, 503}] do
      {conn, log} = with_log(fn -> post(ctx.member, @run, action(g, points)) end)
      assert log =~ if(status == 500, do: "Plugin operation failed", else: "Plugin unavailable")
      refute log =~ "sentinel"
      assert %{"errors" => %{"detail" => _}} = json_response(conn, status)
      refute conn.resp_body =~ "sentinel"
    end
  end

  @tag :oauth
  test "OAuth management uses revisions and rejects stale writes after re-enable", %{
    scope: scope,
    attrs: attrs
  } do
    conn = oauth(scope)

    assert json_response(
             get(
               put_req_header(
                 conn,
                 "x-goodbase-account",
                 GoodBase.AccountsFixtures.account_fixture().slug
               ),
               @inventory
             ),
             404
           )

    assert %{"data" => [%{"revision" => 0, "installed" => %{"contract_id" => contract}}]} =
             json_response(get(conn, @inventory), 200)

    assert {:ok, _} =
             OpenApiSpex.cast_value(
               json_response(get(conn, @detail), 200),
               PluginSchemas.management(:show)
             )

    assert contract == attrs.contract_id
    body = %{change: "enable", revision: 0, config: attrs}

    assert %{"data" => %{"revision" => 1, "generation" => g}} =
             json_response(patch(conn, @detail, body), 200)

    assert %{"data" => %{"revision" => 1, "generation" => ^g}} =
             json_response(patch(conn, @detail, %{body | revision: 1, change: "configure"}), 200)

    assert json_response(patch(conn, @detail, body), 409)
    assert json_response(patch(conn, @detail, %{body | change: "disable", revision: 1}), 422)

    assert json_response(
             patch(conn, @detail, %{
               body
               | change: "configure",
                 revision: 1,
                 config: %{attrs | capabilities: ["unknown"]}
             }),
             422
           )

    assert %{"data" => %{"revision" => 2}} =
             json_response(patch(conn, @detail, %{change: "disable", revision: 1}), 200)

    assert json_response(get(conn, @read), 404)

    assert %{"data" => %{"generation" => fresh}} =
             json_response(patch(conn, @detail, %{body | revision: 2}), 200)

    refute fresh == g
    assert json_response(post(conn, @run, action(g)), 409)
    refute_received {:called, _, _, _}
    assert json_response(post(conn, @run, action(fresh)), 200)
    assert_received {:called, "adjust", _, _}
  end

  @tag :oauth
  test "configure replaces capabilities and invalidates outstanding forms", ctx do
    conn = oauth(ctx.scope)
    g = enable(ctx)

    body = %{
      change: "configure",
      revision: 1,
      config: %{ctx.attrs | capabilities: ~w(balance adjust)}
    }

    assert %{"data" => %{"revision" => 2, "generation" => fresh}} =
             json_response(patch(conn, @detail, body), 200)

    refute fresh == g
    assert json_response(post(conn, @run, action(g)), 409)

    assert json_response(
             get(conn, "#{@list}/#{@id}/reads/lookup?count=1&name=a&active=true"),
             404
           )

    refute_received {:called, _, _, _}
  end

  def entries, do: put_in(Installed.entries(), [@id, :secret_slots], %{"key" => false})
  defdelegate ready?(account, plugin), to: Installed
  def choices(_, @id, "key"), do: {:ok, [{"Primary", "opaque-v2"}]}
  def fetch(_, @id, "key", "sentinel", :verify), do: {:ok, :verified}

  defmodule ManagementCatalog do
    def entries do
      schema = GoodBase.PluginConfigurationFixtures.installed()

      base = %{
        Installed.entries()["acme.loyalty"]
        | surface: %{},
          capabilities: [],
          workers: %{},
          contract_id: "example-v1"
      }

      %{
        "acme.account" => %{base | settings: schema.fields, secret_slots: schema.secret_slots},
        "acme.host" => %{base | activation: :installation, native: true}
      }
    end

    def ready?(_, _), do: true
    def choices(_, "acme.account", "token"), do: {:ok, [{"Primary", "opaque-v1"}]}
  end

  @tag :oauth
  test "inventory matches the client fixture and installation changes are forbidden", ctx do
    TestEnv.put_env_on_exit(:goodbase, Activation,
      catalog: ManagementCatalog,
      secrets: ManagementCatalog
    )

    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    id = "acme.host"

    host = %{
      id: id,
      activation: :installation,
      version: nil,
      handlers: [],
      registrations: [],
      capabilities: [],
      contract_id: "example-v1"
    }

    catalog = %{Plugins.catalog() | by_id: %{id => host}, order: [id], requires: %{id => []}}
    :persistent_term.put(Hooks, %{previous | plugins: catalog})
    assert {:ok, %{^id => :active}} = Plugins.Host.sync()

    conn = oauth(ctx.scope)
    inventory = json_response(get(conn, @inventory), 200)
    assert {:ok, _} = OpenApiSpex.cast_value(inventory, PluginSchemas.management(:installed))
    fixture = Path.expand("../../../../fixtures/plugins/management.json", __DIR__)
    assert inventory == Jason.decode!(File.read!(fixture))

    for row <- inventory["data"] do
      assert %{"data" => ^row} =
               json_response(get(conn, @inventory <> "/" <> row["plugin_id"]), 200)
    end

    assert json_response(
             patch(conn, @inventory <> "/acme.host", %{change: "disable", revision: 0}),
             403
           )
  end

  @tag :oauth
  test "write-only management returns a receipt without retained configuration", ctx do
    enable(ctx)
    conn = oauth(ctx.scope, scope: "api:write")

    {:ok, _} =
      Authorization.set_account_permissions(ctx.scope.account, :custom, ["plugins:manage"])

    assert json_response(get(conn, @detail), 403)

    for revision <- [1, 2] do
      response =
        json_response(patch(conn, @detail, %{revision: revision, change: "disable"}), 200)

      assert %{"data" => %{"enabled" => false, "revision" => 2} = receipt} = response
      assert Enum.sort(Map.keys(receipt)) == ~w(enabled generation plugin_id revision)
      assert {:ok, _} = OpenApiSpex.cast_value(response, PluginSchemas.management(:update))
    end
  end

  @tag :oauth
  test "read-only OAuth cannot select credentials or edit", ctx do
    TestEnv.put_env_on_exit(:goodbase, Activation, catalog: __MODULE__, secrets: __MODULE__)
    read = oauth(ctx.scope, scope: "api:read")

    assert %{"data" => %{"editable" => false, "credentials" => [%{"choices" => []}]}} =
             json_response(get(read, @detail), 200)

    assert json_response(patch(read, @detail, %{change: "disable", revision: 0}), 403)
  end

  @tag :oauth
  test "inventory redacts secret versions and rechecks management permissions", ctx do
    conn = oauth(ctx.scope)
    TestEnv.put_env_on_exit(:goodbase, Activation, catalog: __MODULE__, secrets: __MODULE__)

    assert %{
             "data" => %{
               "mode" => "account",
               "editable" => true,
               "host_managed" => false,
               "credentials" => [
                 %{
                   "key" => "key",
                   "choices" => [%{"label" => "Primary", "version" => "opaque-v2"}]
                 }
               ]
             }
           } = json_response(get(conn, @detail), 200)

    change = fn op, rev, command ->
      config = %{ctx.attrs | secret_refs: %{"key" => command}}
      patch(conn, @detail, %{revision: rev, change: op, config: config})
    end

    response = change.("enable", 0, %{replace: "sentinel"})
    assert %{"data" => %{"revision" => 1}} = json_response(response, 200)
    assert %{"data" => %{"secret_slots" => ["key"]}} = json_response(get(conn, @detail), 200)
    refute response.resp_body =~ "sentinel"

    assert %{"data" => %{"revision" => 1}} =
             json_response(change.("configure", 1, "keep"), 200)

    assert %{"errors" => %{"config.secret_refs.key" => ["invalid"]}} =
             json_response(change.("configure", 1, %{replace: "sentinel", extra: true}), 422)

    assert Repo.get_by!(Binding, account_id: ctx.scope.account.id).secret_refs == %{
             "key" => "sentinel"
           }

    for path <- [@inventory, @detail] do
      result = get(conn, path)
      assert json_response(result, 200)
      refute result.resp_body =~ "sentinel"
      refute result.resp_body =~ "secret_refs"
    end

    assert %{"data" => %{"revision" => 2}} =
             json_response(change.("configure", 1, "clear"), 200)

    assert %{"data" => %{"secret_slots" => []}} = json_response(get(conn, @detail), 200)
    assert Repo.get_by!(Binding, account_id: ctx.scope.account.id).secret_refs == %{}

    {:ok, _} = Authorization.set_account_permissions(ctx.scope.account, :custom, ["plugins:view"])
    assert json_response(patch(conn, @detail, %{revision: 2, change: "disable"}), 403)

    assert %{"data" => %{"editable" => false, "credentials" => [%{"choices" => []}]}} =
             json_response(get(conn, @detail), 200)

    Repo.delete!(ctx.scope.account_user)
    assert json_response(get(conn, @detail), 404)
  end

  test "upstream spec declares six fixed operations and no account inventory" do
    spec = ApiSpec.spec(:upstream) |> Jason.encode!()
    refute spec =~ @id
    paths = Jason.decode!(spec)["paths"]

    for {path, method, scope, permission} <- [
          {@list, "get", "api:read", nil},
          {@list <> "/{id}/reads/{operation}", "get", "api:read", nil},
          {@list <> "/{id}/actions/{operation}", "post", "api:write", nil},
          {@inventory, "get", "api:read", "plugins:view"},
          {@inventory <> "/{id}", "get", "api:read", "plugins:view"},
          {@inventory <> "/{id}", "patch", "api:write", "plugins:manage"}
        ] do
      op = paths[path][method]
      assert op["x-access"]["scope"] == scope
      assert op["x-access"]["permission"] == permission
      refute op["x-access"]["cross_account"]
      assert op["responses"]["200"]["content"]["application/json"]["schema"]["properties"]["data"]
      assert op["responses"]["503"]
      if method != "get", do: assert(op["requestBody"]["required"])
    end
  end
end
