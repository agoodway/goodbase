defmodule GoodBase.WebMCPTest do
  use GoodBase.DataCase, async: false
  import GoodBase.{AccountsFixtures, AuthorizationFixtures, TestEnv}
  alias GoodBase.WebMCP
  alias GoodBase.WebMCP.Schema

  @v Path.expand("../fixtures/webmcp/v1.json", __DIR__) |> File.read!() |> Jason.decode!()
  @allowed ["demo.search"]

  defmodule Demo do
    @behaviour GoodBase.WebMCP.Provider
    @impl true
    def tools do
      [d] = GoodBase.WebMCPTest.descriptors()

      [
        Map.merge(
          %{
            name: d["name"],
            description: d["description"],
            input_schema: d["inputSchema"],
            permission: "members:view",
            read_only: true
          },
          Process.get(:override, %{})
        )
      ]
    end

    @impl true
    def call("demo.search", %{"q" => q}, %{account_user: %{id: id}}) when is_binary(id) do
      send(self(), :provider_called)
      if q == "raise", do: raise("private")
      {:ok, %{"items" => [%{"id" => "1", "label" => q}]}}
    end
  end

  def descriptors, do: @v["list"]["reply"]["tools"]

  setup do
    put_env_on_exit(:goodbase, WebMCP, enabled: true)
    put_env_on_exit(:goodbase, :extra_webmcp_components, demo: Demo)
    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :owner)
    %{scope: account_scope_fixture(user, account)}
  end

  test "write receipts reject replay and expired or mismatched proposals", %{scope: scope} do
    Application.put_env(:goodbase, WebMCP, enabled: true, writes_enabled: true)
    Process.put(:override, %{read_only: false})
    {_, pending} = WebMCP.request(scope, [], @allowed, "demo.search", %{"q" => "Ada"})
    assert pending
    other = account_fixture()
    account_user_fixture(scope.user, other, :owner)
    foreign = account_scope_fixture(scope.user, other)
    assert WebMCP.confirm(foreign, @allowed, pending)["error"] == "unavailable"
    expired = %{pending | expires: System.monotonic_time(:second) - 1}
    assert WebMCP.confirm(scope, @allowed, expired)["error"] == "unavailable"
    assert WebMCP.confirm(scope, [], pending)["error"] == "unavailable"
    refute_received :provider_called
    assert WebMCP.confirm(scope, @allowed, pending)["ok"]
    assert_received :provider_called
    assert WebMCP.confirm(scope, @allowed, pending)["error"] == "unavailable"
    refute_received :provider_called
  end

  test "canonical discovery and projection", %{scope: scope} do
    assert WebMCP.list(scope, @allowed) == @v["list"]["reply"]
    assert call(scope, @v["call"]["input"]) == @v["call"]["reply"]
    assert_received :provider_called
  end

  test "invalid requests never dispatch", %{scope: scope} do
    for args <- [
          @v["invalid"]["args"],
          %{},
          %{"q" => "a", "extra" => true},
          %{"q" => String.duplicate("a", 81)},
          nil,
          %{q: "Ada"}
        ] do
      assert WebMCP.call(scope, @allowed, "demo.search", args) == %{
               "ok" => false,
               "error" => "invalid"
             }

      refute_received :provider_called
    end
  end

  test "access and page restrictions apply equally", %{scope: scope} do
    for denied <- [
          nil,
          %{scope | permissions: MapSet.new()},
          %{scope | account_user: nil},
          %{scope | impersonator: %{}},
          put_in(scope.user.superadmin, true)
        ] do
      unavailable(denied, @allowed)
    end

    unavailable(scope, [])
    assert call(scope, @v["denied"]) == %{"ok" => false, "error" => "unavailable"}
    refute_received :provider_called
  end

  test "malformed or conflicting registrations fail closed", %{scope: scope} do
    [descriptor] = descriptors()

    for override <- [
          %{read_only: 1},
          %{input_schema: Map.put(descriptor["inputSchema"], "anyOf", [])},
          %{permission: "unknown"}
        ] do
      Process.put(:override, override)
      unavailable(scope, @allowed)
    end

    Process.delete(:override)

    for entries <- [[demo: Demo, duplicate: Demo], [demo: false], [demo: String]] do
      Application.put_env(:goodbase, :extra_webmcp_components, entries)
      unavailable(scope, @allowed)
    end

    Application.put_env(:goodbase, :extra_webmcp_components, demo: Demo)
    Application.delete_env(:goodbase, WebMCP)
    unavailable(scope, @allowed)
  end

  test "flat fields validate types and enum membership" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "flag" => %{"type" => "boolean"},
        "n" => %{"type" => "integer", "enum" => [1, 2]}
      },
      "additionalProperties" => false
    }

    assert Schema.supported?(schema)
    assert Schema.valid?(schema, %{"flag" => true, "n" => 2})
    refute Schema.valid?(schema, %{"flag" => "true"})
    refute Schema.valid?(schema, %{"n" => 3})
    refute Schema.valid?(schema, %{"n" => 1.0})
    refute Schema.supported?(put_in(schema, ["properties", "flag", "pattern"], ".*"))
  end

  test "each outcome emits only safe metadata", %{scope: scope} do
    event = [:goodbase, :web_mcp, :call]
    id = make_ref()
    :ok = :telemetry.attach(id, event, &__MODULE__.capture/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    for {input, metadata} <- [
          {@v["denied"], %{outcome: :unavailable}},
          {@v["invalid"], %{outcome: :invalid, name: "demo.search"}},
          {@v["call"]["input"], %{outcome: :ok, name: "demo.search"}},
          {%{"name" => "demo.search", "args" => %{"q" => "raise"}},
           %{outcome: :failed, name: "demo.search"}}
        ] do
      result = call(scope, input)
      if metadata.outcome == :failed, do: assert(result == %{"ok" => false, "error" => "failed"})
      assert_received {:event, %{duration: duration}, ^metadata}
      assert duration >= 0
      refute_received {:event, _, _}
    end
  end

  def capture(_, measurements, metadata, pid), do: send(pid, {:event, measurements, metadata})
  defp call(scope, input), do: WebMCP.call(scope, @allowed, input["name"], input["args"])

  defp unavailable(scope, allowed) do
    assert WebMCP.list(scope, allowed) == %{"tools" => []}

    assert WebMCP.call(scope, allowed, "demo.search", %{"q" => "Ada"}) == %{
             "ok" => false,
             "error" => "unavailable"
           }

    refute_received :provider_called
  end
end
