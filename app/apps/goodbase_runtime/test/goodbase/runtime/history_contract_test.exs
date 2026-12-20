defmodule GoodBase.Runtime.HistoryContractTest do
  use ExUnit.Case, async: false
  import GoodBase.Runtime.History.Fakes, only: [fixture: 1]

  alias GoodBase.Runtime
  alias GoodBase.Runtime.Contract.{Envelope, Features}
  alias GoodBase.Runtime.{Development, Dispatch, Generation, Identity}
  alias GoodBase.Runtime.History.Fakes.{Cursor, Feature, Store}

  @features [{"history.v1", Feature}]

  defp meta do
    hello = fixture("hello")

    %{
      runtime_id: hello["runtime_id"],
      worktree_id: hello["worktree_id"],
      captured_at: hello["captured_at"],
      duration_ms: hello["duration_ms"]
    }
  end

  for name <- ~w(status_error page_error get_error context_error) do
    test "local failure preserves #{name}" do
      expected = fixture("valid")[unquote(name)]["response"]
      code = String.to_existing_atom(expected["error"]["code"])
      assert {:error, ^expected} = Envelope.failure(expected["operation"], meta(), code)

      for profile <- [:production, :offline] do
        assert {:error, %{"operation" => "unknown"}} =
                 Envelope.failure(expected["operation"], Map.put(meta(), :profile, profile), code)
      end
    end
  end

  test "hello remains unchanged and both overview generations validate" do
    wire = Path.expand("../../fixtures/wire/responses/hello.json", __DIR__)
    assert fixture("hello") == Jason.decode!(File.read!(wire))
    req = fixture("invalid")["unknown_group"]["request"]

    for key <- ~w(old extended) do
      expected = fixture("overview")[key]
      assert {:ok, ^expected} = Envelope.success(req, meta(), expected["data"])
    end
  end

  test "a partial source cannot produce a complete envelope even if a reader omits its gap" do
    {:ok, features} = Features.bind(@features)
    %{"request" => req, "response" => expected} = fixture("valid")["page"]

    assert {:ok, ^expected} =
             Envelope.success(req, Map.put(meta(), :features, features), expected["data"])
  end

  test "VM and MCP continuations are distinct across a clock regression" do
    %{"vm" => vm, "mcp" => mcp} = fixture("cursors")
    [first, last] = fixture("pages")
    assert {:ok, ^first} = Store.page(%{"source" => "logger", "limit" => 2}, 1000)
    assert first["next_cursor"] == vm["token"]
    assert mcp["continuation"] == vm["token"]
    refute mcp["handle"] == vm["token"]
    [c, b, a] = first["records"] ++ last["records"]
    assert [c["id"], b["id"], a["id"]] == ~w(l_3 l_2 l_1)
    assert c["at"] < b["at"] and b["at"] == a["at"]
    assert %{"anchor" => ^b, "before" => [^a], "after" => [^c]} = fixture("context")
    assert Map.keys(b["fields"]) == fixture("fields")[b["source"]][b["event"]]
    position = vm["position"]
    key = :crypto.strong_rand_bytes(32)
    token = Cursor.encode(position, key)
    assert {:ok, ^position} = Cursor.decode(token, key)
    assert {:error, :invalid_cursor} = Cursor.decode(token, :crypto.strong_rand_bytes(32))
  end

  test "only complete groups bind" do
    assert {:ok, features} = Features.bind(@features)
    assert Enum.sort(Map.keys(features)) == Enum.sort(Feature.operations())
    assert {:error, :invalid_registry} = Features.bind([{"history.v1", Runtime.Diagnostics}])
  end

  test "invalid feature projections and routing fail closed" do
    {:ok, features} = Features.bind(@features)

    for {name, %{"request" => req, "response" => res}} <- fixture("invalid") do
      request = Map.put(req, "runtime_id", res["runtime_id"])

      assert {:error, %{"error" => %{"code" => code}}} =
               Envelope.success(request, Map.put(meta(), :features, features), res["data"])

      assert code ==
               Map.get(
                 %{"wrong_target" => "stale_instance", "unknown_operation" => "invalid_request"},
                 name,
                 "invalid_projection"
               )
    end
  end

  defp dispatch(grants) do
    [{Generation, slots}] = Development.children()
    {Dispatch, opts} = List.keyfind(slots[:workers], Dispatch, 0)
    refute List.keymember?(opts[:features], "history.v1", 0)
    start_supervised!({Identity, app_dir: Path.expand("../../../../..", __DIR__)})

    start_supervised!(
      {Dispatch,
       Keyword.merge(opts,
         features: @features,
         grants: MapSet.new(grants),
         component_count: fn -> 6 end
       )}
    )
  end

  test "denied history grant" do
    dispatch(["inspection.v1"])

    assert {:error, %{"operation" => "history.status", "error" => %{"code" => "access_denied"}}} =
             Runtime.request("history.status", %{})
  end

  test "authorized dispatch returns projected records and history gaps" do
    dispatch(["inspection.v1", "history.v1"])

    for name <- ~w(status page get context) do
      %{"request" => request, "response" => expected} = fixture("valid")[name]
      assert {:ok, actual} = Runtime.request(request["operation"], request["params"])
      assert actual["coverage"] == expected["coverage"]
      assert actual["data"] == expected["data"]
    end
  end
end
