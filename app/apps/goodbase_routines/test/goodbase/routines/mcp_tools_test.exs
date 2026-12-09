defmodule GoodBase.Routines.MCPToolsTest do
  use GoodBaseWeb.MCPCase, async: false

  alias GoodBase.MCP.Policy
  alias GoodBase.Repo
  alias GoodBase.Routines.AccountRun
  alias GoodBase.Routines.Example.Flows.GreetingFlow
  alias PgFlow.Worker.Bootstrap

  setup_all do
    GoodBase.MCPEnv.put_mcp_server(GoodBase.Routines.MCP.Server)
  end

  setup :setup_mcp_account

  setup do
    # Workers compile flows at boot. Tests have no worker, so compile it here.
    {:ok, _} = Bootstrap.prepare(Repo, GreetingFlow.__pgflow_definition__())
    :ok
  end

  # {:ok, structured content} or {:error, tool error text}.
  defp tool(mcp, name, arguments \\ %{}) do
    conn = post_mcp(build_conn(), mcp.account, mcp.token, call(name, 1, arguments))

    case json_response(conn, 200) do
      %{"result" => %{"isError" => true, "content" => [%{"text" => text} | _]}} -> {:error, text}
      %{"result" => %{"structuredContent" => content}} -> {:ok, content}
    end
  end

  defp owner_mcp do
    %{mcp: mcp} = setup_mcp_account(%{})
    mcp
  end

  defp mcp_for(%{user: user, account: account}),
    do: %{account: account, token: access_token(user, account)}

  defp greet_signal(mcp, agent_id, signal, name) do
    tool(mcp, "ask_agent", %{
      "agent" => "greeter",
      "agent_id" => agent_id,
      "signal" => signal,
      "data" => %{"name" => name}
    })
  end

  describe "tools/list" do
    test "advertises the nine routines tools and whoami", %{mcp: mcp} do
      conn = post_mcp(build_conn(), mcp.account, mcp.token, request(1, "tools/list"))
      tools = json_response(conn, 200)["result"]["tools"]

      assert tools |> Enum.map(& &1["name"]) |> Enum.sort() ==
               ~w(ask_agent describe_flow get_run list_actions list_agents list_flows
                  list_runs run_action start_flow whoami)
    end
  end

  describe "flow tools" do
    test "a registered flow is listed and described", %{mcp: mcp} do
      assert {:ok, %{"flows" => flows}} = tool(mcp, "list_flows")

      assert %{"steps" => ["greet", "shout"]} =
               Enum.find(flows, &(&1["slug"] == "example_greeting"))

      assert {:ok, %{"steps" => steps}} =
               tool(mcp, "describe_flow", %{"flow" => "example_greeting"})

      assert %{"slug" => "shout", "depends_on" => ["greet"], "type" => "single"} in steps
    end

    test "a flow can be started and its run read back", %{mcp: mcp} do
      assert {:ok, %{"run_id" => run_id, "status" => "started"}} =
               tool(mcp, "start_flow", %{
                 "flow" => "example_greeting",
                 "input" => %{"name" => "Ada"}
               })

      assert {:ok, run} = tool(mcp, "get_run", %{"run_id" => run_id})
      assert %{"flow" => "example_greeting", "input" => %{"name" => "Ada"}} = run
      assert run["steps"] |> Enum.map(& &1["step_slug"]) |> Enum.sort() == ["greet", "shout"]

      assert {:ok, %{"runs" => [%{"run_id" => ^run_id}]}} =
               tool(mcp, "list_runs", %{"flow" => "example_greeting", "status" => "started"})

      assert {:ok, %{"runs" => []}} = tool(mcp, "list_runs", %{"status" => "completed"})
    end

    test "another account cannot read a run", %{mcp: mcp} do
      {:ok, %{"run_id" => run_id}} =
        tool(mcp, "start_flow", %{"flow" => "example_greeting", "input" => %{"name" => "Ada"}})

      other = owner_mcp()

      assert {:error, "No run " <> _} = tool(other, "get_run", %{"run_id" => run_id})
      assert {:ok, %{"runs" => []}} = tool(other, "list_runs")
    end

    test "unknown flows and runs are tool errors", %{mcp: mcp} do
      assert {:error, "Unknown flow nope" <> _} = tool(mcp, "start_flow", %{"flow" => "nope"})

      assert {:error, "No run " <> _} =
               tool(mcp, "get_run", %{"run_id" => Ecto.UUID.generate()})

      assert {:error, "No run " <> _} = tool(mcp, "get_run", %{"run_id" => "not-a-uuid"})
    end
  end

  describe "action tools" do
    test "a registered action is listed with its schema", %{mcp: mcp} do
      assert {:ok, %{"actions" => actions}} = tool(mcp, "list_actions")
      greet = Enum.find(actions, &(&1["name"] == "greet"))

      assert greet["parameters_schema"]["required"] == ["name"]
    end

    test "a registered action can be run", %{mcp: mcp} do
      assert {:ok, %{"message" => "Hi, Ada!"}} =
               tool(mcp, "run_action", %{
                 "action" => "greet",
                 "params" => %{"name" => "Ada", "greeting" => "Hi"}
               })
    end

    test "an action that starts a flow records it under the caller's account", %{mcp: mcp} do
      assert {:ok, %{"run_id" => run_id}} =
               tool(mcp, "run_action", %{
                 "action" => "start_greeting_flow",
                 "params" => %{"name" => "Ada"}
               })

      assert {:ok, %{"status" => "started"}} = tool(mcp, "get_run", %{"run_id" => run_id})
    end

    @tag capture_log: true
    test "invalid params and unknown actions are tool errors", %{mcp: mcp} do
      assert {:error, message} = tool(mcp, "run_action", %{"action" => "greet"})
      assert message =~ "required :name"

      assert {:error, "Unknown action nope" <> _} = tool(mcp, "run_action", %{"action" => "nope"})
    end
  end

  describe "agent tools" do
    setup do
      {:ok, agent_id: "greeter-#{System.unique_integer([:positive])}"}
    end

    test "a registered agent is listed with its signals", %{mcp: mcp} do
      assert {:ok, %{"agents" => agents}} = tool(mcp, "list_agents")

      assert %{"signals" => ["greet", "start_greeting_flow"]} =
               Enum.find(agents, &(&1["name"] == "greeter"))
    end

    test "a flow an agent starts belongs to the caller's account", %{mcp: mcp, agent_id: id} do
      assert {:ok, %{"state" => %{"message" => "Hello, Ada!"}}} =
               greet_signal(mcp, id, "greet", "Ada")

      assert {:ok, %{"state" => %{"run_id" => run_id}}} =
               greet_signal(mcp, id, "start_greeting_flow", "Ada")

      assert {:ok, %{"status" => "started"}} = tool(mcp, "get_run", %{"run_id" => run_id})
      assert {:error, "No run " <> _} = tool(owner_mcp(), "get_run", %{"run_id" => run_id})
    end

    test "two accounts keep separate state for the same agent_id", %{mcp: mcp, agent_id: id} do
      other = owner_mcp()

      assert {:ok, _} = greet_signal(mcp, id, "greet", "Ada")

      assert {:ok, %{"state" => %{"message" => "Hello, Bo!"}}} =
               greet_signal(other, id, "greet", "Bo")

      # Ada's instance kept its own state: a signal with no new message leaves it.
      assert {:ok, %{"state" => %{"run_id" => run_id, "message" => "Hello, Ada!"}}} =
               greet_signal(mcp, id, "start_greeting_flow", "Ada")

      assert run_id != ""
    end

    test "bad signals and bad data are tool errors", %{mcp: mcp, agent_id: id} do
      base = %{"agent" => "greeter", "agent_id" => id}

      assert {:error, "greeter accepts: greet, start_greeting_flow"} =
               tool(mcp, "ask_agent", Map.put(base, "signal", "dance"))

      assert {:error, message} = tool(mcp, "ask_agent", Map.put(base, "signal", "greet"))
      assert message =~ "required :name"
    end
  end

  describe "permissions" do
    test "a Member may list but not start, run or ask, and nothing runs" do
      mcp = mcp_for(member_with_template_role("member"))

      assert {:ok, %{"flows" => [_ | _]}} = tool(mcp, "list_flows")

      for {name, args} <- [
            {"start_flow", %{"flow" => "example_greeting", "input" => %{"name" => "Ada"}}},
            {"run_action", %{"action" => "start_greeting_flow", "params" => %{"name" => "Ada"}}},
            {"ask_agent",
             %{
               "agent" => "greeter",
               "signal" => "start_greeting_flow",
               "data" => %{"name" => "A"}
             }}
          ] do
        conn = post_mcp(build_conn(), mcp.account, mcp.token, call(name, 9, args))

        assert %{"error" => %{"code" => -32_003, "message" => "Missing permission: routines:run"}} =
                 json_response(conn, 200)
      end

      assert Repo.aggregate(AccountRun, :count) == 0
    end

    test "the server fails validation when the routines feature is not in the catalog" do
      config = Application.get_env(:goodbase, GoodBase.Authorization)
      on_exit(fn -> Application.put_env(:goodbase, GoodBase.Authorization, config) end)

      features = List.delete(config[:features], GoodBase.Routines.Permissions)

      Application.put_env(
        :goodbase,
        GoodBase.Authorization,
        Keyword.put(config, :features, features)
      )

      assert {:error, message} = Policy.build(GoodBase.Routines.MCP.Server)
      assert message =~ "routines:"
    end
  end
end
