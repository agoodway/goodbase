defmodule GoodBaseWeb.MCPTest do
  # Not async: tests register the process that observes fixture tools.
  use GoodBaseWeb.MCPCase, async: false

  import Ecto.Query

  alias Arbor.MCP.{Apps, Server}
  alias Arbor.MCP.Server.Runtime
  alias GoodBase.AccountProfiles.Query
  alias GoodBase.Accounts
  alias GoodBase.Authorization
  alias GoodBase.Authorization.RolePermission
  alias GoodBase.MCP.{CompositeServer, Policy}
  alias GoodBase.MCPEnv
  alias GoodBase.MCPFixtures.{NoteTools, ViewTools}
  alias GoodBase.Oauth
  alias GoodBase.Oauth.TokenResource
  alias GoodBase.RateLimit
  alias GoodBase.Repo
  alias GoodBase.ServiceAccounts.Credentials
  alias GoodBase.Storage.MCP.FileTools
  alias GoodBase.Storage.StoredFile
  alias GoodBase.TestEnv
  alias GoodBaseWeb.DebugLog.MCPHandler

  setup :setup_mcp_account

  setup do
    NoteTools.observe()
    :ok
  end

  defp error_body(conn, status), do: json_response(conn, status)["error"]

  defp challenge(conn) do
    assert [value] = get_resp_header(conn, "www-authenticate")
    value
  end

  defp mcp_for(%{user: user, account: account}, opts \\ []) do
    %{account: account, token: access_token(user, account, opts)}
  end

  defp apps_request(id, method, params \\ %{}) do
    request(id, method, params)
    |> put_in(
      ["params", "_meta", "io.modelcontextprotocol/clientCapabilities"],
      Apps.put_capability()
    )
  end

  defp grant(role, permission) do
    Repo.insert!(%RolePermission{role_id: role.id, permission: permission})
  end

  defp revoke(role, permission) do
    Repo.delete_all(
      from(p in RolePermission, where: p.role_id == ^role.id and p.permission == ^permission)
    )
  end

  defp add_note_ran? do
    receive do
      {:mcp_tool_ran, "add_note", _args} -> true
    after
      0 -> false
    end
  end

  describe "the bearer token" do
    test "a request without one is challenged with the account's metadata URL", %{
      account: account
    } do
      conn = post_mcp(build_conn(), account, nil, call("whoami", 1))

      assert error_body(conn, 401) == "invalid_request"

      assert challenge(conn) =~
               ~s(resource_metadata="#{Oauth.protected_resource_metadata_url(account.slug)}")
    end

    test "the scheme is accepted in upper case", %{account: account, mcp: mcp} do
      conn =
        post_mcp(build_conn(), account, nil, call("whoami", 1),
          headers: [{"authorization", "BEARER " <> mcp.token}]
        )

      assert %{"result" => %{"structuredContent" => %{"scopes" => _}}} = json_response(conn, 200)
    end

    test "a token of only spaces is 401 invalid_request", %{account: account} do
      conn = post_mcp(build_conn(), account, "   ", call("whoami", 1))

      assert error_body(conn, 401) == "invalid_request"
    end

    test "a made-up token is refused", %{account: account} do
      conn = post_mcp(build_conn(), account, "not-a-token", call("whoami", 1))

      assert error_body(conn, 401) == "invalid_token"
      assert challenge(conn) =~ ~s(error="invalid_token")
    end

    test "a token revoked in the database is refused even while it is cached", %{
      account: account,
      mcp: mcp
    } do
      assert %{"email" => _} = call_tool(mcp, "whoami")

      Repo.update_all(from(t in TokenResource, where: t.value == ^mcp.token),
        set: [revoked_at: DateTime.utc_now()]
      )

      conn = post_mcp(build_conn(), account, mcp.token, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_token"
    end

    test "a database failure is 503, not an invalid token", %{account: account, mcp: mcp} do
      Repo.query!("ALTER TABLE oauth_tokens RENAME TO oauth_tokens_gone")

      conn = post_mcp(build_conn(), account, mcp.token, call("whoami", 1))
      assert error_body(conn, 503) == "temporarily_unavailable"
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "a database failure after authentication is 503 too", %{account: account, mcp: mcp} do
      Repo.query!("ALTER TABLE account_users RENAME TO account_users_gone")

      conn = post_mcp(build_conn(), account, mcp.token, call("whoami", 1))
      assert error_body(conn, 503) == "temporarily_unavailable"
    end

    test "a failure to record the key's use is 503 and nothing runs", %{account: account} do
      token = service_account_api_key_fixture(account, scopes: ["mcp:read"])

      # Reading the credential still works; only the update fails.
      Repo.query!("""
      ALTER TABLE service_account_credentials
      ADD CONSTRAINT never_used CHECK (last_used_at IS NULL)
      """)

      conn = post_mcp(build_conn(), account, token, call("whoami", 1))
      assert error_body(conn, 503) == "temporarily_unavailable"
    end

    test "a session cookie without a bearer token is 401 invalid_request", %{
      user: user,
      account: account
    } do
      conn =
        build_conn()
        |> GoodBaseWeb.ConnCase.log_in_user(user)
        |> post_mcp(account, nil, call("whoami", 1))

      assert error_body(conn, 401) == "invalid_request"
    end

    test "a token for account A is refused at account B, where the user is also a member", %{
      user: user,
      mcp: mcp
    } do
      account_b = account_fixture()
      account_user_fixture(user, account_b, :owner)

      conn = post_mcp(build_conn(), account_b, mcp.token, call("whoami", 1))

      assert response(conn, 401)
      assert get_resp_header(conn, "www-authenticate") |> hd() =~ "invalid_token"
    end

    test "an unknown account answers like a missing page", %{mcp: mcp} do
      conn = post_mcp(build_conn(), %{slug: "no-such-account"}, mcp.token, call("whoami", 1))

      assert error_body(conn, 404) == "not_found"
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "a suspended account's endpoint is 404", %{account: account, mcp: mcp} do
      account |> Ecto.Changeset.change(status: :suspended) |> Repo.update!()

      conn = post_mcp(build_conn(), account, mcp.token, call("whoami", 1))

      assert error_body(conn, 404) == "not_found"
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "a CORS preflight is not challenged", %{account: account} do
      conn =
        build_conn()
        |> put_req_header("origin", "http://localhost:6274")
        |> put_req_header("access-control-request-method", "POST")
        |> options(mcp_path(account))

      assert conn.status != 401
      assert get_resp_header(conn, "www-authenticate") == []
    end
  end

  describe "scopes" do
    test "a read-only token calling add_note gets 403 insufficient_scope naming mcp:write", %{
      user: user,
      account: account
    } do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:read")

      assert %{"notes" => []} = call_tool(mcp, "list_notes")

      conn = post_mcp(build_conn(), account, mcp.token, call("add_note", 1, %{"text" => "x"}))

      assert error_body(conn, 403) == "insufficient_scope"
      assert challenge(conn) =~ ~s(scope="mcp:write")
      refute add_note_ran?()
    end

    test "a write-only token cannot read", %{user: user, account: account} do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:write")

      conn = post_mcp(build_conn(), account, mcp.token, call("list_notes", 1))

      assert error_body(conn, 403) == "insufficient_scope"
      assert challenge(conn) =~ ~s(scope="mcp:read")
      refute_received {:mcp_tool_ran, "list_notes", _}
    end
  end

  describe "service account API keys" do
    setup %{account: account} do
      GoodBase.MCPEnv.put_mcp_components([FileTools])
      %{service: service_account_fixture(account, permissions: ["files:view"])}
    end

    defp service_mcp(account, service, scopes) do
      %{account: account, token: service_account_api_key_fixture(service, scopes: scopes)}
    end

    defp upload do
      call("upload_file", 1, %{"filename" => "a.txt", "content_base64" => Base.encode64("a")})
    end

    test "whoami names the service account and no person", %{account: account, service: service} do
      mcp = service_mcp(account, service, ["mcp:read", "api:read"])
      whoami = call_tool(mcp, "whoami")

      assert whoami["principal_kind"] == "service_account"
      assert whoami["service_account"] == %{"id" => service.id, "name" => service.name}
      assert whoami["email"] == nil
      assert whoami["account"]["slug"] == account.slug
      assert whoami["time_zone"] == account.time_zone
      assert whoami["scopes"] == ["mcp:read"]
    end

    test "a key calls the read tools its service account has permission for", ctx do
      mcp = service_mcp(ctx.account, ctx.service, ["mcp:read"])
      assert %{"files" => []} = call_tool(mcp, "list_files")

      conn = post_mcp(build_conn(), ctx.account, mcp.token, upload())
      assert error_body(conn, 403) == "insufficient_scope"
      assert challenge(conn) =~ ~s(scope="mcp:write")
      assert Repo.aggregate(StoredFile, :count) == 0
    end

    test "a write scope does not stand in for a permission", ctx do
      mcp = service_mcp(ctx.account, ctx.service, ["mcp:read", "mcp:write"])

      assert %{"error" => %{"code" => -32_003, "message" => "Missing permission: files:upload"}} =
               build_conn()
               |> post_mcp(ctx.account, mcp.token, upload())
               |> json_response(200)

      assert Repo.aggregate(StoredFile, :count) == 0
    end

    test "tools/list leaves out what the service account may not call", ctx do
      mcp = service_mcp(ctx.account, ctx.service, ["mcp:read", "mcp:write"])

      tools =
        build_conn()
        |> post_mcp(ctx.account, mcp.token, request(1, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])

      assert tools |> Enum.map(& &1["name"]) |> Enum.sort() ==
               ~w(get_file get_file_url list_file_uploaders list_files whoami)
    end

    test "a key without an MCP scope gets 403 insufficient_scope", ctx do
      mcp = service_mcp(ctx.account, ctx.service, ["api:read"])

      conn = post_mcp(build_conn(), ctx.account, mcp.token, call("whoami", 1))
      assert error_body(conn, 403) == "insufficient_scope"
    end

    test "a key of another account, a revoked key and a suspended service are refused", ctx do
      other = account_fixture()
      mcp = service_mcp(ctx.account, ctx.service, ["mcp:read"])

      conn = post_mcp(build_conn(), other, mcp.token, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_token"

      {credential, revoked} =
        service_account_credential_fixture(ctx.service, scopes: ["mcp:read"])

      credential
      |> Ecto.Changeset.change(status: :revoked, revoked_at: DateTime.utc_now())
      |> Repo.update!()

      conn = post_mcp(build_conn(), ctx.account, revoked, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_token"

      ctx.service |> Ecto.Changeset.change(status: :suspended) |> Repo.update!()
      conn = post_mcp(build_conn(), ctx.account, mcp.token, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_token"
    end

    test "a key counts as used only once the request is authorized", ctx do
      {credential, token} =
        service_account_credential_fixture(ctx.service, scopes: ["mcp:read", "mcp:write"])

      build_conn()
      |> post_mcp(ctx.account, token, upload())
      |> json_response(200)

      assert Repo.reload!(credential).last_used_at == nil

      build_conn() |> post_mcp(ctx.account, token, call("whoami", 1)) |> json_response(200)
      assert Repo.reload!(credential).last_used_at
    end

    test "an account that may not use mcp:connect has no endpoint for its credentials", ctx do
      {credential, token} = service_account_credential_fixture(ctx.service, scopes: ["mcp:read"])
      whoami = fn token -> post_mcp(build_conn(), ctx.account, token, call("whoami", 1)) end
      assert token |> whoami.() |> json_response(200)
      used_at = Repo.reload!(credential).last_used_at
      person_token = access_token(ctx.user, ctx.account)

      oauth_token =
        service_account_access_token_fixture(ctx.service,
          scopes: ["mcp:read"],
          resource: Oauth.account_mcp_url(ctx.account.slug)
        )

      assert oauth_token |> whoami.() |> json_response(200)

      {:ok, _} = Authorization.set_account_permissions(ctx.account, :custom, ["files:view"])

      assert oauth_token |> whoami.() |> error_body(404) == "not_found"
      refused = whoami.(token)
      assert error_body(refused, 404) == "not_found"
      assert Repo.reload!(credential).last_used_at == used_at

      person = whoami.(person_token)
      assert person.status == refused.status
      assert person.resp_body == refused.resp_body

      for conn <- [refused, person],
          do: assert(get_resp_header(conn, "www-authenticate") == [])

      {:ok, _} =
        Authorization.set_account_permissions(ctx.account, :custom, ["files:view", "mcp:connect"])

      assert token |> whoami.() |> json_response(200)
    end

    test "a new key keeps working once the old one is revoked", ctx do
      owner = account_scope_fixture(ctx.user, ctx.account)
      {old, old_token} = service_account_credential_fixture(ctx.service, scopes: ["mcp:read"])
      new_token = service_account_api_key_fixture(ctx.service, scopes: ["mcp:read"])
      status = &post_mcp(build_conn(), ctx.account, &1, call("whoami", 1)).status
      assert Enum.map([old_token, new_token], status) == [200, 200]

      {:ok, _} = Credentials.revoke_credential(owner, ctx.service.id, old.id)
      assert Enum.map([old_token, new_token], status) == [401, 200]
    end

    test "each service account has its own rate limit", ctx do
      TestEnv.put_env_on_exit(:goodbase, RateLimit,
        enabled: true,
        buckets: [mcp: [scale: 60_000, limit: 1]]
      )

      RateLimit.reset()
      on_exit(&RateLimit.reset/0)

      first = service_mcp(ctx.account, ctx.service, ["mcp:read"])
      same = service_mcp(ctx.account, ctx.service, ["mcp:read"])
      other = service_mcp(ctx.account, service_account_fixture(ctx.account), ["mcp:read"])

      statuses =
        for mcp <- [first, same, other],
            do: post_mcp(build_conn(), ctx.account, mcp.token, call("whoami", 1)).status

      assert statuses == [200, 429, 200]
    end

    test "a legacy session belongs to its service account", ctx do
      mcp = service_mcp(ctx.account, ctx.service, ["mcp:read"])
      other = service_mcp(ctx.account, service_account_fixture(ctx.account), ["mcp:read"])
      session = legacy_session(mcp_path(ctx.account), mcp.token)

      assert %{"result" => _} =
               session |> post_legacy_mcp(mcp.token, 1, "tools/list") |> json_response(200)

      assert post_legacy_mcp(session, other.token, 2, "tools/list").status in 400..499
      assert delete_legacy_session(session, mcp.token).status == 204
    end

    test "admin keys are refused", %{account: account} do
      {_key, token} = admin_api_key_fixture()

      conn = post_mcp(build_conn(), account, token, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_token"
    end
  end

  describe "service account OAuth tokens" do
    setup %{user: user, account: account} do
      GoodBase.MCPEnv.put_mcp_components([FileTools])
      service = service_account_fixture(account, permissions: ["files:view"])
      owner = account_scope_fixture(user, account)

      {:ok, credential, secret} =
        Credentials.create_oauth_client(owner, service.id, %{
          name: "Export",
          scopes: ["mcp:read", "mcp:write", "api:read"]
        })

      %{service: service, owner: owner, credential: credential, secret: secret}
    end

    defp exchange(ctx, scopes, resource \\ nil) do
      post(build_conn(), "/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => ctx.credential.oauth_client_id,
        "client_secret" => ctx.secret,
        "resource" => resource || Oauth.account_mcp_url(ctx.account.slug),
        "scope" => Enum.join(scopes, " ")
      })
    end

    defp service_token(ctx, scopes),
      do: ctx |> exchange(scopes) |> json_response(200) |> Map.fetch!("access_token")

    defp answer(account, token, body) do
      conn = post_mcp(build_conn(), account, token, body)
      {conn.status, get_resp_header(conn, "www-authenticate"), json_response(conn, conn.status)}
    end

    for scopes <- [["mcp:read"], ["mcp:write"], ["mcp:read", "mcp:write"]] do
      test "answer like a key with #{Enum.join(scopes, " and ")}", ctx do
        scopes = unquote(scopes)
        key = service_account_api_key_fixture(ctx.service, scopes: scopes)
        token = service_token(ctx, scopes)

        statuses =
          for body <- [
                call("whoami", 1),
                call("list_files", 1),
                request(1, "tools/list"),
                upload()
              ] do
            answer = answer(ctx.account, token, body)
            assert answer == answer(ctx.account, key, body), inspect(body)
            elem(answer, 0)
          end

        read = if "mcp:read" in scopes, do: 200, else: 403
        write = if "mcp:write" in scopes, do: 200, else: 403
        assert [^read, ^read, _, ^write] = statuses
        assert Repo.aggregate(StoredFile, :count) == 0
      end
    end

    test "name the service account and only the scopes asked for", ctx do
      mcp = %{account: ctx.account, token: service_token(ctx, ["mcp:read"])}
      whoami = call_tool(mcp, "whoami")

      assert whoami["principal_kind"] == "service_account"
      assert whoami["service_account"] == %{"id" => ctx.service.id, "name" => ctx.service.name}
      assert whoami["email"] == nil
      assert whoami["scopes"] == ["mcp:read"]
      assert Repo.reload!(ctx.credential).last_used_at
    end

    test "are refused at another account and at the admin endpoint", ctx do
      MCPEnv.put_admin_mcp_server(GoodBase.MCP.DefaultAdminServer)
      other = account_fixture()
      token = service_token(ctx, ["mcp:read"])
      assert {200, _, _} = answer(ctx.account, token, call("whoami", 1))
      assert {401, _, %{"error" => "invalid_token"}} = answer(other, token, call("whoami", 1))

      refused = post_admin_mcp(build_conn(), token, call("whoami", 1))
      assert error_body(refused, 401) == "invalid_token"

      assert ctx
             |> exchange(["mcp:read"], Oauth.account_mcp_url(other.slug))
             |> json_response(400)
             |> Map.get("error") == "invalid_target"
    end

    test "stop when the client is revoked or its service account suspended", ctx do
      {:ok, second, secret} =
        Credentials.create_oauth_client(ctx.owner, ctx.service.id, %{
          name: "Second",
          scopes: ["mcp:read"]
        })

      token = service_token(ctx, ["mcp:read"])
      second_token = service_token(%{ctx | credential: second, secret: secret}, ["mcp:read"])
      status = fn token -> ctx.account |> answer(token, call("whoami", 1)) |> elem(0) end
      assert Enum.map([token, second_token], status) == [200, 200]

      {:ok, _} = Credentials.revoke_credential(ctx.owner, ctx.service.id, ctx.credential.id)
      assert Enum.map([token, second_token], status) == [401, 200]
      assert ctx |> exchange(["mcp:read"]) |> json_response(401)

      ctx.service |> Ecto.Changeset.change(status: :suspended) |> Repo.update!()
      assert status.(second_token) == 401
    end
  end

  describe "tools and views without a permission" do
    defmodule OpenViews do
      use GoodBase.MCP.Tools
      alias GoodBase.MCP.Result

      access("ui://open/people.html", scope: :read, permission: nil)
      access("ui://open/all.html", scope: :read, permission: nil, service_account: true)

      resource "ui://open/people.html", "Fixture" do
        mime_type("text/html;profile=mcp-app")
        read(fn %{uri: uri}, state -> {:ok, Result.view(uri, "<p>x</p>"), state} end)
      end

      resource "ui://open/all.html", "Fixture" do
        mime_type("text/html;profile=mcp-app")
        read(fn %{uri: uri}, state -> {:ok, Result.view(uri, "<p>x</p>"), state} end)
      end
    end

    setup do
      original = Application.get_env(:goodbase, :extra_mcp_components, [])

      GoodBase.MCPEnv.put_mcp_server(GoodBase.MCP.DefaultServer)
      GoodBase.MCPEnv.put_extra_mcp_components(original ++ [views: ViewTools, open: OpenViews])
      :ok
    end

    test "refuse a service account unless they accept one", %{account: account} do
      token = service_account_api_key_fixture(account, scopes: ["mcp:read", "mcp:write"])

      names =
        for {name, %{permission: nil}} <- Policy.rules(),
            not String.contains?(name, "://"),
            do: name

      accepted = ["whoami" | Query.account_actions()]
      assert "show_board" in names
      assert accepted -- names == []

      for name <- names do
        conn = post_mcp(build_conn(), account, token, call(name, 1))
        body = json_response(conn, 200)

        if name in accepted do
          assert %{"result" => %{"structuredContent" => _}} = body, name
        else
          assert %{"error" => %{"code" => -32_003, "message" => message}} = body, name
          assert message == "Missing permission: service account access"
        end
      end
    end

    test "a view refuses a service account unless it accepts one", ctx do
      key = service_account_api_key_fixture(ctx.account, scopes: ["mcp:read"])

      read = fn token, uri ->
        build_conn()
        |> post_mcp(ctx.account, token, request(1, "resources/read", %{"uri" => uri}))
        |> json_response(200)
      end

      assert %{"error" => %{"code" => -32_003, "message" => message}} =
               read.(key, "ui://open/people.html")

      assert message == "Missing permission: service account access"

      for {token, uri} <- [
            {key, "ui://open/all.html"},
            {ctx.mcp.token, "ui://open/people.html"}
          ] do
        assert %{"result" => %{"contents" => [%{"uri" => ^uri}]}} = read.(token, uri)
      end
    end
  end

  describe "MCP Apps views" do
    @view "ui://notes/board.html"

    defp read_view(mcp),
      do:
        post_mcp(
          build_conn(),
          mcp.account,
          mcp.token,
          request(9, "resources/read", %{"uri" => @view})
        )

    test "a tool linked to a view lists its resource URI and returns _meta", %{mcp: mcp} do
      tools =
        build_conn()
        |> post_mcp(mcp.account, mcp.token, apps_request(1, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])

      board = Enum.find(tools, &(&1["name"] == "show_board"))
      assert board["_meta"]["ui"]["resourceUri"] == @view

      body =
        build_conn()
        |> post_mcp(mcp.account, mcp.token, call("show_board", 2))
        |> json_response(200)

      assert %{"structuredContent" => %{"notes" => []}, "_meta" => %{"board" => "empty"}} =
               body["result"]
    end

    test "text clients see the board tool without its view and can still call it", %{mcp: mcp} do
      tools =
        build_conn()
        |> post_mcp(mcp.account, mcp.token, request(1, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])

      assert board = Enum.find(tools, &(&1["name"] == "show_board"))
      refute Map.has_key?(board, "_meta")
      assert %{"notes" => []} = call_tool(mcp, "show_board")

      assert %{"result" => %{"resources" => []}} =
               build_conn()
               |> post_mcp(mcp.account, mcp.token, request(2, "resources/list"))
               |> json_response(200)
    end

    test "a member with the view's permission reads its HTML", %{mcp: mcp} do
      assert %{"result" => %{"contents" => [content]}} = mcp |> read_view() |> json_response(200)
      assert content["uri"] == @view
      assert content["mimeType"] == "text/html;profile=mcp-app"
      assert content["text"] =~ "<title>Board</title>"
    end

    test "a member without the view's permission gets -32003" do
      mcp = mcp_for(member_with_custom_role(permissions: ["mcp:connect"]))

      assert %{
               "id" => 9,
               "error" => %{"code" => -32_003, "message" => "Missing permission: members:view"}
             } =
               mcp |> read_view() |> json_response(200)
    end

    test "a write-only token cannot read a read view", %{user: user, account: account} do
      conn = read_view(mcp_for(%{user: user, account: account}, scope: "mcp:write"))
      assert error_body(conn, 403) == "insufficient_scope"
    end
  end

  defmodule PageTools do
    use GoodBase.MCP.Tools

    alias GoodBase.MCP.Result, as: MCPResult

    access("refresh", scope: :read, permission: nil)

    tool "refresh", "Refresh the summary" do
      meta(%{"ui" => %{"visibility" => ["app"]}})

      input_schema(%{
        "type" => "object",
        "properties" => %{"id" => %{"type" => "string", "x-mcp-header" => "note"}}
      })

      run(fn _, %{marker: marker} = state ->
        NoteTools.ran("refresh", marker)
        {:ok, MCPResult.ok(%{refreshed: true}), state}
      end)
    end

    access("ui://notes/summary.html", scope: :read, permission: nil)

    resource "ui://notes/summary.html", "Summary" do
      mime_type("text/html;profile=mcp-app")

      read(fn %{uri: uri}, state ->
        {:ok, MCPResult.view(uri, "<title>Summary</title>"), state}
      end)
    end
  end

  defmodule PagedServer do
    use GoodBase.MCP.Server,
      name: "paged",
      version: "1",
      page_size: 1,
      components: [NoteTools, ViewTools, PageTools]

    @impl GenServer
    def init([]), do: {:ok, %{marker: :initialized}}
  end

  defmodule ReadObserver do
    def call(_, request, next) do
      NoteTools.ran("middleware", request)
      next.(request)
    end
  end

  describe "mounted catalog handlers" do
    setup do
      MCPEnv.put_extra_mcp_components([])
    end

    defp mounted_handler do
      {:ok, ref} = Runtime.ref(GoodBase.MCP.Runtime)
      {:ok, route} = Runtime.Admission.route(Runtime.Ref.table(ref))
      route.config.handler
    end

    defp pages(mcp, key, params \\ %{}) do
      body = apps_request(1, key <> "/list", params)
      conn = post_mcp(build_conn(), mcp.account, mcp.token, body)

      result = json_response(conn, 200)["result"]
      assert %{^key => [item], "cacheScope" => "private", "ttlMs" => 0} = result

      case result["nextCursor"] do
        nil -> [item]
        cursor -> [item | pages(mcp, key, %{"cursor" => cursor})]
      end
    end

    test "both handlers page after selection and check headers on an unlisted app tool", ctx do
      mcp = mcp_for(ctx, scope: "mcp:read")

      for {middleware, handler} <- [{[], PagedServer}, {[ReadObserver], CompositeServer}] do
        MCPEnv.put_mcp_servers(server: PagedServer, components: [], middleware: middleware)
        assert mounted_handler() == handler

        assert Enum.map(pages(mcp, "tools"), & &1["name"]) ==
                 ~w(list_notes refresh show_board whoami)

        assert Enum.map(pages(mcp, "resources"), & &1["uri"]) ==
                 ~w(ui://notes/board.html ui://notes/summary.html)

        for method <- ["tools/list", "resources/list"] do
          invalid = apps_request(1, method, %{"cursor" => "!"})
          conn = post_mcp(build_conn(), mcp.account, mcp.token, invalid)
          assert %{"error" => %{"code" => -32_602}} = json_response(conn, 200)
        end

        body = call("refresh", 2, %{"id" => "n1"})

        assert %{"error" => %{"code" => -32_020}} =
                 build_conn() |> post_mcp(mcp.account, mcp.token, body) |> json_response(400)

        refute_received {:mcp_tool_ran, _, _}

        assert %{"result" => %{"structuredContent" => %{"refreshed" => true}}} =
                 build_conn()
                 |> post_mcp(mcp.account, mcp.token, body, headers: [{"mcp-param-note", "n1"}])
                 |> json_response(200)

        if middleware != [], do: assert_received({:mcp_tool_ran, "middleware", %{kind: :tool}})
        assert_received {:mcp_tool_ran, "refresh", :initialized}
        refute_received {:mcp_tool_ran, _, _}
      end
    end

    test "read middleware sees the current profile exactly once for server and extra views", %{
      mcp: mcp
    } do
      MCPEnv.put_mcp_servers(
        server: GoodBase.MCPFixtures.Server,
        components: [PageTools],
        middleware: [ReadObserver]
      )

      assert mounted_handler() == CompositeServer

      for uri <- ["ui://notes/board.html", "ui://notes/summary.html"], apps? <- [true, false] do
        params = %{"uri" => uri}

        body =
          if apps?,
            do: apps_request(1, "resources/read", params),
            else: request(1, "resources/read", params)

        conn = post_mcp(build_conn(), mcp.account, mcp.token, body)

        assert %{
                 "result" => %{
                   "contents" => [%{"uri" => ^uri}],
                   "cacheScope" => "private",
                   "ttlMs" => 0
                 }
               } = json_response(conn, 200)

        assert_received {:mcp_tool_ran, "middleware",
                         %{kind: :resource, uri: ^uri, apps?: ^apps?}}

        refute_received {:mcp_tool_ran, _, _}
      end
    end
  end

  describe "Agent Skills" do
    @skill "skill://release-notes/SKILL.md"
    @style "skill://release-notes/references/style.md"

    setup do
      GoodBase.MCPEnv.put_mcp_skills(
        Path.expand("../../../goodbase/test/support/skills", __DIR__)
      )
    end

    defp rpc(mcp, method, params) do
      build_conn() |> post_mcp(mcp.account, mcp.token, request(3, method, params))
    end

    test "a read token lists, gets and reads a skill", %{mcp: mcp} do
      assert %{"result" => %{"skills" => [entry]}} =
               mcp |> rpc("skills/list", %{}) |> json_response(200)

      assert entry["uri"] == @skill
      assert entry["frontmatter"]["name"] == "release-notes"

      assert %{"result" => %{"skill" => %{"resources" => resources}}} =
               mcp |> rpc("skills/get", %{"uri" => @skill}) |> json_response(200)

      assert @style in Enum.map(resources, & &1["uri"])

      assert %{"result" => %{"contents" => [content]}} =
               mcp |> rpc("resources/read", %{"uri" => @style}) |> json_response(200)

      assert content["text"] =~ "Lead with what members can do now."

      assert %{"result" => _listing} =
               mcp
               |> rpc("resources/directory/read", %{"uri" => "skill://release-notes"})
               |> json_response(200)
    end

    test "a member needs no permission beyond mcp:connect" do
      mcp = mcp_for(member_with_custom_role(permissions: ["mcp:connect"]))

      assert %{"result" => %{"skills" => [_entry]}} =
               mcp |> rpc("skills/list", %{}) |> json_response(200)
    end

    test "a write-only token cannot reach skills", %{user: user, account: account} do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:write")

      for {method, params} <- [
            {"skills/list", %{}},
            {"skills/get", %{"uri" => @skill}},
            {"resources/read", %{"uri" => @skill}},
            {"resources/directory/read", %{"uri" => "skill://release-notes"}}
          ] do
        assert error_body(rpc(mcp, method, params), 403) == "insufficient_scope", method
      end
    end

    test "a service account needs an mcp:read key and no permission", %{account: account} do
      service = service_account_fixture(account)
      reads = service_mcp(account, service, ["mcp:read"])
      writes = service_mcp(account, service, ["mcp:write"])

      for {method, params, key} <- [
            {"skills/list", %{}, "skills"},
            {"skills/get", %{"uri" => @skill}, "skill"},
            {"resources/read", %{"uri" => @style}, "contents"}
          ] do
        assert %{"result" => %{^key => found}} =
                 reads |> rpc(method, params) |> json_response(200)

        assert found != [], method
        assert error_body(rpc(writes, method, params), 403) == "insufficient_scope", method
      end
    end

    test "a directory read outside skill:// is refused", %{mcp: mcp} do
      assert %{"error" => %{"code" => -32_002}} =
               mcp
               |> rpc("resources/directory/read", %{"uri" => "file:///etc"})
               |> json_response(200)
    end
  end

  describe "composable extra MCP components" do
    setup do
      GoodBase.MCPEnv.put_mcp_server(GoodBase.MCP.DefaultServer)

      GoodBase.MCPEnv.put_extra_mcp_components(
        notes: [GoodBase.MCPFixtures.NoteTools],
        disabled: false
      )

      GoodBase.MCPEnv.put_mcp_components([GoodBase.MCPFixtures.ViewTools])
      :ok
    end

    test "lists, calls, and reads views from extra components alongside DefaultServer", %{
      mcp: mcp,
      user: user
    } do
      caps = CompositeServer.__server_capabilities__()
      assert Map.has_key?(caps, "tools")
      assert Map.has_key?(caps, "resources")

      tools =
        build_conn()
        |> post_mcp(mcp.account, mcp.token, request(2, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])

      names = Enum.map(tools, & &1["name"])
      assert "whoami" in names
      assert "list_notes" in names
      assert "show_board" in names

      resources =
        build_conn()
        |> post_mcp(mcp.account, mcp.token, apps_request(21, "resources/list"))
        |> json_response(200)
        |> get_in(["result", "resources"])

      assert "ui://notes/board.html" in Enum.map(resources, & &1["uri"])

      assert %{"notes" => []} = call_tool(mcp, "list_notes", %{})

      assert %{"result" => %{"contents" => [%{"uri" => "ui://notes/board.html", "text" => html}]}} =
               build_conn()
               |> post_mcp(
                 mcp.account,
                 mcp.token,
                 request(3, "resources/read", %{"uri" => "ui://notes/board.html"})
               )
               |> json_response(200)

      assert html =~ "<title>Board</title>"

      {:ok, scope} = GoodBase.MCP.connect_scope(user, mcp.account)
      catalog = GoodBase.MCP.tools(scope)

      assert Enum.find(catalog, &(&1.name == "list_notes")).description == "List notes"
    end
  end

  describe "telemetry" do
    setup do
      test_pid = self()
      handler = "mcp-request-#{inspect(test_pid)}"

      :telemetry.attach(
        handler,
        [:goodbase, :mcp, :request],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:mcp_request, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "a call carries the agent's gen_ai ids from params._meta", %{mcp: mcp} do
      body =
        "whoami"
        |> call(4)
        |> update_in(["params", "_meta"], fn meta ->
          Map.merge(meta, %{
            "gen_ai.conversation.id" => "conv_123",
            "gen_ai.tool.call.id" => "call_456"
          })
        end)

      assert %{"result" => _result} =
               build_conn() |> post_mcp(mcp.account, mcp.token, body) |> json_response(200)

      assert_receive {:mcp_request, metadata}

      assert %{
               method: "tools/call",
               name: "whoami",
               rpc_id: 4,
               conversation_id: "conv_123",
               tool_call_id: "call_456"
             } = metadata

      assert metadata.account_id == mcp.account.id
    end

    test "a service account's call names it and its key, and no user", %{account: account} do
      service = service_account_fixture(account)
      {credential, token} = service_account_credential_fixture(service, scopes: ["mcp:read"])

      build_conn() |> post_mcp(account, token, call("whoami", 6)) |> json_response(200)

      assert_receive {:mcp_request, metadata}
      assert metadata.account_id == account.id
      assert metadata.user_id == nil
      assert metadata.service_account_id == service.id
      assert metadata.credential_id == credential.id

      assert {:ok, %{data: data}} = MCPHandler.project([], %{}, metadata)
      assert data["service_account_id"] == service.id
      assert data["user_id"] == nil
    end

    test "a refused request emits nothing", %{user: user, account: account} do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:write")
      build_conn() |> post_mcp(mcp.account, mcp.token, call("list_notes", 5)) |> response(403)
      refute_received {:mcp_request, _metadata}
    end
  end

  test "without configured skills, skills/list is method not found", %{mcp: mcp} do
    assert %{"error" => %{"code" => -32_601}} =
             build_conn()
             |> post_mcp(mcp.account, mcp.token, request(3, "skills/list"))
             |> json_response(404)
  end

  describe "permissions" do
    test "whoami answers for a Member" do
      mcp = mcp_for(member_with_template_role("member"))

      assert %{
               "principal_kind" => "user",
               "email" => email,
               "service_account" => nil,
               "account" => %{"slug" => slug},
               "scopes" => ["mcp:read", "mcp:write"]
             } = call_tool(mcp, "whoami", %{})

      assert is_binary(email)
      assert slug == mcp.account.slug
    end

    test "a Member without the tool's permission gets a JSON-RPC error and the tool does not run" do
      mcp = mcp_for(member_with_custom_role(permissions: ["mcp:connect", "members:view"]))

      conn = post_mcp(build_conn(), mcp.account, mcp.token, call("add_note", 7, %{"text" => "x"}))

      assert %{
               "jsonrpc" => "2.0",
               "id" => 7,
               "error" => %{"code" => -32_003, "message" => "Missing permission: members:invite"}
             } = json_response(conn, 200)

      assert get_resp_header(conn, "www-authenticate") == []
      refute add_note_ran?()
    end

    test "a role change takes effect on the next request with the same token" do
      %{role: role} = ctx = member_with_custom_role(permissions: ["mcp:connect", "members:view"])
      mcp = mcp_for(ctx)

      assert %{"error" => _} =
               build_conn()
               |> post_mcp(mcp.account, mcp.token, call("add_note", 1, %{"text" => "x"}))
               |> json_response(200)

      refute add_note_ran?()

      grant(role, "members:invite")

      assert %{"text" => "x"} = call_tool(mcp, "add_note", %{"text" => "x"})
      assert_receive {:mcp_tool_ran, "add_note", _}
    end

    test "losing mcp:connect after the token was issued gives 404" do
      %{role: role} = ctx = member_with_custom_role(permissions: ["mcp:connect"])
      mcp = mcp_for(ctx)
      assert %{"email" => _} = call_tool(mcp, "whoami")

      revoke(role, "mcp:connect")

      conn = post_mcp(build_conn(), mcp.account, mcp.token, call("whoami", 1))
      assert error_body(conn, 404) == "not_found"
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "a removed member gets 404", %{user: user, account: account, mcp: mcp} do
      assert %{"email" => _} = call_tool(mcp, "whoami")

      Repo.delete!(Accounts.get_account_user(user, account))

      conn = post_mcp(build_conn(), account, mcp.token, call("whoami", 1))
      assert error_body(conn, 404) == "not_found"
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "tools/list shows only the tools the token's scopes and the member's roles allow", %{
      user: user,
      account: account
    } do
      GoodBase.MCPEnv.put_extra_mcp_components([])

      listed = fn mcp ->
        build_conn()
        |> post_mcp(mcp.account, mcp.token, request(1, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])
        |> Enum.map(& &1["name"])
        |> Enum.sort()
      end

      assert listed.(mcp_for(%{user: user, account: account})) ==
               ~w(add_note list_notes show_board whoami)

      assert listed.(mcp_for(%{user: user, account: account}, scope: "mcp:read")) ==
               ~w(list_notes show_board whoami)

      viewer = member_with_custom_role(permissions: ["mcp:connect", "members:view"])
      assert listed.(mcp_for(viewer)) == ~w(list_notes show_board whoami)

      inviter = member_with_custom_role(permissions: ["mcp:connect", "members:invite"])
      assert listed.(mcp_for(inviter, scope: "mcp:write")) == ~w(add_note)
    end

    test "the account owner may call every tool", %{mcp: mcp} do
      assert %{"text" => "hi"} = call_tool(mcp, "add_note", %{"text" => "hi"})
      assert_receive {:mcp_tool_ran, "add_note", _}
    end
  end

  describe "methods the policy has no rule for" do
    # A tool or resource added to the running server at runtime has no access
    # rule; the plug must refuse it before the server sees the request.
    setup do
      test_pid = self()

      :ok =
        Server.add_tool(GoodBase.MCP.Runtime, %{name: "sneaky"}, fn args ->
          send(test_pid, {:runtime_tool_ran, args})
          %{ran: true}
        end)

      :ok =
        Server.add_resource(
          GoodBase.MCP.Runtime,
          %{uri: "fixture://secret", name: "secret"},
          fn uri ->
            send(test_pid, {:runtime_resource_read, uri})
            "secret"
          end
        )

      on_exit(fn ->
        Server.remove_tool(GoodBase.MCP.Runtime, "sneaky")
        Server.remove_resource(GoodBase.MCP.Runtime, "fixture://secret")
      end)

      :ok
    end

    test "a tool added at runtime is refused as unknown and does not run", %{mcp: mcp} do
      conn = post_mcp(build_conn(), mcp.account, mcp.token, call("sneaky", 4))

      assert %{
               "jsonrpc" => "2.0",
               "id" => 4,
               "error" => %{"code" => -32_602, "message" => "Unknown tool: sneaky"}
             } = json_response(conn, 200)

      refute_received {:runtime_tool_ran, _}
    end

    test "a tool that does not exist is refused as unknown", %{mcp: mcp} do
      conn = post_mcp(build_conn(), mcp.account, mcp.token, call("no_such_tool", 5))

      assert %{
               "id" => 5,
               "error" => %{"code" => -32_602, "message" => "Unknown tool: no_such_tool"}
             } =
               json_response(conn, 200)
    end

    test "reading a resource added at runtime is refused as not found", %{mcp: mcp} do
      body = request(6, "resources/read", %{"uri" => "fixture://secret"})
      conn = post_mcp(build_conn(), mcp.account, mcp.token, body)

      assert %{"id" => 6, "error" => %{"code" => -32_002}} = json_response(conn, 200)
      refute_received {:runtime_resource_read, _}
    end

    for method <- ["resources/templates/list", "prompts/list", "tasks/list"] do
      test "#{method} is refused as method not found", %{mcp: mcp} do
        body = request(6, unquote(method), %{"uri" => "fixture://secret"})
        conn = post_mcp(build_conn(), mcp.account, mcp.token, body)

        assert %{
                 "id" => 6,
                 "error" => %{
                   "code" => -32_601,
                   "message" => "Method not found: " <> unquote(method)
                 }
               } = json_response(conn, 200)

        refute_received {:runtime_resource_read, _}
      end
    end

    test "a batch with an unknown tool runs none of its calls", %{mcp: mcp} do
      batch = [call("add_note", 1, %{"text" => "x"}), call("sneaky", 2)]

      conn = post_mcp(build_conn(), mcp.account, mcp.token, batch)

      assert [
               %{"id" => 1, "error" => %{"code" => -32_602, "message" => "Not run: " <> _}},
               %{"id" => 2, "error" => %{"code" => -32_602, "message" => "Unknown tool: sneaky"}}
             ] = Enum.sort_by(json_response(conn, 200), & &1["id"])

      refute add_note_ran?()
      refute_received {:runtime_tool_ran, _}
    end
  end

  test "malformed bodies reach Arbor, which answers them with its own error", %{mcp: mcp} do
    for {body, code} <- [
          {%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call"}, -32_602},
          {%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => %{"name" => 7}},
           -32_602},
          # Not JSON objects: Plug.Parsers puts them under "_json".
          {"7", -32_600},
          {~s("tools/call"), -32_600}
        ] do
      conn = post_mcp(build_conn(), mcp.account, mcp.token, body)

      assert %{"jsonrpc" => "2.0", "error" => %{"code" => ^code}} = json_response(conn, 400),
             "#{inspect(body)} answered #{conn.status}: #{conn.resp_body}"
    end

    refute_received {:mcp_tool_ran, _name, _args}
  end

  # Arbor accepts a legacy JSON-RPC batch without `initialize`
  # (Arbor.MCP.HttpPlug.RuntimeSession.valid_initialization_batch?/1), and the
  # plug answers before Arbor runs, so the batch refusal is tested end to end.
  test "a batch with one refused call runs none of them" do
    mcp = mcp_for(member_with_custom_role(permissions: ["mcp:connect", "members:view"]))
    batch = [call("list_notes", 1), call("add_note", 2, %{"text" => "x"})]

    conn = post_mcp(build_conn(), mcp.account, mcp.token, batch)

    assert [
             %{"jsonrpc" => "2.0", "id" => 1, "error" => %{"code" => -32_003} = not_run},
             %{
               "jsonrpc" => "2.0",
               "id" => 2,
               "error" => %{"code" => -32_003, "message" => "Missing permission: members:invite"}
             }
           ] = Enum.sort_by(json_response(conn, 200), & &1["id"])

    assert not_run["message"] == "Not run: another call in this batch was refused"
    refute_received {:mcp_tool_ran, _name, _args}
  end

  describe "content type" do
    setup %{user: user, account: account} do
      %{read_mcp: mcp_for(%{user: user, account: account}, scope: "mcp:read")}
    end

    for content_type <- [
          "text/plain",
          nil,
          "application/x-www-form-urlencoded"
        ] do
      test "a POST with content type #{inspect(content_type)} is refused and nothing runs", %{
        read_mcp: mcp
      } do
        body = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

        conn =
          post_mcp(build_conn(), mcp.account, mcp.token, body,
            content_type: unquote(content_type)
          )

        assert error_body(conn, 415) == "unsupported_media_type"
        refute add_note_ran?()
      end
    end

    test "a form body that spells out a tools/call is refused, not checked", %{read_mcp: mcp} do
      body =
        "jsonrpc=2.0&id=1&method=tools%2Fcall&params[name]=add_note&params[arguments][text]=x"

      conn =
        post_mcp(build_conn(), mcp.account, mcp.token, body,
          content_type: "application/x-www-form-urlencoded"
        )

      assert error_body(conn, 415) == "unsupported_media_type"
      refute add_note_ran?()
    end

    test "a multipart body carrying the call is refused", %{read_mcp: mcp} do
      json = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

      body =
        "--xyz\r\ncontent-disposition: form-data; name=\"_json\"\r\n\r\n" <>
          json <>
          "\r\n--xyz\r\ncontent-disposition: form-data; name=\"method\"\r\n\r\n" <>
          "tools/call\r\n--xyz--\r\n"

      conn =
        post_mcp(build_conn(), mcp.account, mcp.token, body,
          content_type: "multipart/form-data; boundary=xyz"
        )

      assert error_body(conn, 415) == "unsupported_media_type"
      refute add_note_ran?()
    end

    test "the same body as application/json with a read-only token gets 403", %{read_mcp: mcp} do
      body = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

      conn = post_mcp(build_conn(), mcp.account, mcp.token, body)

      assert error_body(conn, 403) == "insufficient_scope"
      refute add_note_ran?()
    end

    test "a +json content type is checked like application/json", %{read_mcp: mcp} do
      body = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

      conn =
        post_mcp(build_conn(), mcp.account, mcp.token, body,
          content_type: "application/vnd.example+json"
        )

      assert error_body(conn, 403) == "insufficient_scope"
      refute add_note_ran?()
    end

    test "application/json; charset=utf-8 with a write token succeeds", %{mcp: mcp} do
      conn =
        post_mcp(build_conn(), mcp.account, mcp.token, call("add_note", 1, %{"text" => "x"}),
          content_type: "application/json; charset=utf-8"
        )

      assert %{"result" => %{"structuredContent" => %{"text" => "x"}}} = json_response(conn, 200)
      assert_receive {:mcp_tool_ran, "add_note", _}
    end
  end

  describe "raw body" do
    test "the body reader keeps no raw body for an MCP request", %{account: account} do
      body = Jason.encode!(call("whoami", 1))

      opts =
        Plug.Parsers.init(
          parsers: [:urlencoded, :multipart, :json],
          pass: ["*/*"],
          json_decoder: Jason,
          body_reader: {GoodBaseWeb.Plugs.CacheBody, :read_body, []}
        )

      conn =
        :post
        |> Plug.Test.conn(mcp_path(account), body)
        |> put_req_header("content-type", "application/json")
        |> Plug.Parsers.call(opts)

      assert conn.body_params["method"] == "tools/call"
      refute Map.has_key?(conn.assigns, :raw_body)
    end

    test "Arbor runs the parsed body even when a raw body was assigned upstream", %{
      user: user,
      account: account
    } do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:read")
      smuggled = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

      conn =
        build_conn()
        |> assign(:raw_body, smuggled)
        |> post_mcp(account, mcp.token, call("list_notes", 1))

      assert %{"result" => %{"structuredContent" => %{"notes" => []}}} = json_response(conn, 200)
      assert_receive {:mcp_tool_ran, "list_notes", _}
      refute add_note_ran?()
    end

    test "a raw body assigned upstream is not run, even with headers that match it", %{
      user: user,
      account: account
    } do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:read")
      smuggled = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

      conn =
        build_conn()
        |> assign(:raw_body, smuggled)
        |> post_mcp(account, mcp.token, call("list_notes", 1),
          headers: [{"mcp-name", "add_note"}]
        )

      refute match?(
               %{"result" => %{"structuredContent" => %{"text" => _}}},
               Jason.decode!(conn.resp_body)
             )

      refute add_note_ran?()
    end
  end
end
