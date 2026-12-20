Code.require_file("time_zone_tools_helper.exs", __DIR__)

defmodule GoodBase.MCP.MRTRTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Plug.Conn

  alias Arbor.MCP.HttpPlug
  alias Arbor.MCP.Server.RequestState
  alias GoodBase.{Accounts, Authorization, MCP, MCPEnv, TestEnv}

  @moduletag :mcp
  @protocol "2026-07-28"
  @form %{"elicitation" => %{"form" => %{}}}
  @accept %{"action" => "accept", "content" => %{"time_zone" => "America/Chicago"}}

  setup tags do
    ring =
      if tags[:without_key],
        do: [],
        else: [active_key_id: "test", keys: %{"test" => :crypto.strong_rand_bytes(32)}]

    TestEnv.put_env_on_exit(:arbor_mcp, :request_state, ring)
    MCPEnv.put_mcp_servers(server: MCP.DefaultServer, components: [MCP.TimeZoneTools])
    %{user: user, account: account} = member_with_template_role("owner")
    %{scope: account_scope_fixture(user, account)}
  end

  test "a standard form pauses, resumes once and persists the validated answer", %{scope: scope} do
    assert :ok = RequestState.validate_configuration()
    state = ask(scope)
    assert Accounts.get_account(scope.account.id).time_zone == "Etc/UTC"

    assert %{"result" => %{"structuredContent" => %{"time_zone" => "America/Chicago"}}} =
             answer(scope, state, @accept)

    assert Accounts.get_account(scope.account.id).time_zone == "America/Chicago"
    retry = put_in(@accept, ["content", "time_zone"], "Europe/Paris")
    assert %{"error" => %{"code" => -32_602}} = answer(scope, state, retry)
    assert Accounts.get_account(scope.account.id).time_zone == "America/Chicago"
  end

  test "an empty elicitation capability requests and resumes a standard form", %{scope: scope} do
    caps = %{"elicitation" => %{}}
    state = ask(scope, caps)
    assert Accounts.get_account(scope.account.id).time_zone == "Etc/UTC"

    assert %{"result" => %{"structuredContent" => %{"time_zone" => "America/Chicago"}}} =
             answer(scope, state, @accept, caps)

    assert Accounts.get_account(scope.account.id).time_zone == "America/Chicago"
  end

  test "decline and cancel end the request without writing", %{scope: scope} do
    for action <- ["decline", "cancel"] do
      state = ask(scope)

      assert %{"result" => %{"structuredContent" => %{"status" => ^action}}} =
               answer(scope, state, %{"action" => action})

      assert %{"error" => %{"code" => -32_602}} = answer(scope, state, @accept)
      assert Accounts.get_account(scope.account.id).time_zone == "Etc/UTC"
    end
  end

  test "invalid answers and unsolicited input cannot update the account", %{scope: scope} do
    for content <- [
          %{},
          %{"time_zone" => 12},
          %{"time_zone" => "Mars/Olympus"},
          %{"time_zone" => "Europe/Paris", "account" => "other"}
        ] do
      assert %{"result" => %{"isError" => true}} =
               answer(scope, ask(scope), %{@accept | "content" => content})
    end

    assert %{"result" => %{"isError" => true}} =
             call(scope, %{"inputResponses" => %{"zone" => @accept}})

    assert Accounts.get_account(scope.account.id).time_zone == "Etc/UTC"
  end

  test "Arbor binds the request to both the user and the account", %{scope: scope} do
    state = ask(scope)
    assert %{"error" => %{"code" => -32_602}} = answer(scope, "invalid", @accept)

    other = user_fixture()
    account_user_fixture(other, scope.account, :admin)
    other_scope = account_scope_fixture(other, scope.account)
    assert %{"error" => %{"code" => -32_602}} = answer(other_scope, state, @accept)

    account = account_fixture()
    account_user_fixture(scope.user, account, :owner)
    other_account = account_scope_fixture(scope.user, account)
    assert %{"error" => %{"code" => -32_602}} = answer(other_account, state, @accept)
    assert Accounts.get_account(account.id).time_zone == "Etc/UTC"
    assert Accounts.get_account(scope.account.id).time_zone == "Etc/UTC"
  end

  test "the write checks current permission even with a previously authorized scope", %{
    scope: owner
  } do
    admin = user_fixture()
    membership = account_user_fixture(admin, owner.account, :admin)
    scope = account_scope_fixture(admin, owner.account)
    state = ask(scope)
    member = Authorization.template_role(owner.account.id, "member")
    assert {:ok, _} = Authorization.set_member_roles(owner, membership.id, [member.id])

    assert %{"result" => %{"isError" => true}} = answer(scope, state, @accept)
    assert Accounts.get_account(scope.account.id).time_zone == "Etc/UTC"
  end

  @tag :without_key
  test "only elicitation needs a key, and it fails before any change", %{scope: scope} do
    assert {:error, :request_state_not_configured} = RequestState.validate_configuration()
    assert %{"error" => %{"code" => -32_603}} = call(scope)

    for caps <- [%{}, %{"elicitation" => %{"url" => %{}}}] do
      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]} = result} =
               call(scope, %{}, caps)

      assert text =~ "account settings"
      refute Map.has_key?(result, "inputRequests")
      refute Map.has_key?(result, "requestState")
    end

    assert Accounts.get_account(scope.account.id).time_zone == "Etc/UTC"

    assert %{"result" => %{"structuredContent" => %{"email" => email}}} =
             call(scope, %{"name" => "whoami"}, %{})

    assert email == scope.user.email
  end

  defp ask(scope, capabilities \\ @form) do
    assert %{"result" => result} = call(scope, %{}, capabilities)
    assert result["resultType"] == "input_required"

    assert %{"method" => "elicitation/create", "params" => params} =
             result["inputRequests"]["zone"]

    assert params["mode"] == "form"

    assert %{
             "type" => "object",
             "properties" => %{"time_zone" => %{"type" => "string"}},
             "required" => ["time_zone"]
           } = params["requestedSchema"]

    state = result["requestState"]
    assert is_binary(state) and state != ""
    state
  end

  defp answer(scope, state, response, capabilities \\ @form) do
    call(
      scope,
      %{"requestState" => state, "inputResponses" => %{"zone" => response}},
      capabilities
    )
  end

  defp call(scope, extra \\ %{}, capabilities \\ @form) do
    context = %MCP.Context{scope: scope, oauth_scopes: ["mcp:read", "mcp:write"]}

    opts =
      HttpPlug.init(
        runtime: MCP.Runtime,
        path: "/mcp",
        protocol_mode: :prefer_modern,
        allowed_hosts: :any,
        handler_opts: fn _ -> context end,
        principal_id: fn _, _, _ -> scope.user.id end,
        tenant_id: fn _, _, _ -> scope.account.id end
      )

    params = %{
      "name" => "set_time_zone",
      "arguments" => %{},
      "_meta" => %{
        "io.modelcontextprotocol/protocolVersion" => @protocol,
        "io.modelcontextprotocol/clientCapabilities" => capabilities
      }
    }

    body = %{
      jsonrpc: "2.0",
      id: System.unique_integer([:positive]),
      method: "tools/call",
      params: Map.merge(params, extra)
    }

    conn =
      Plug.Test.conn(:post, "/mcp", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("mcp-protocol-version", @protocol)
      |> put_req_header("mcp-method", "tools/call")
      |> put_req_header("mcp-name", body.params["name"])
      |> HttpPlug.call(opts)

    Jason.decode!(conn.resp_body)
  end
end
