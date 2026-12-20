defmodule GoodBase.WebMCPHooksTest do
  use GoodBase.DataCase, async: false
  use Mimic
  import Ecto.Query
  import GoodBase.{AccountsFixtures, AuthorizationFixtures, TestEnv}
  alias GoodBase.{Accounts, CatalogContributions, Hooks, WebMCP}
  alias GoodBase.Hooks.Handler

  defmodule Settings do
    @behaviour WebMCP.Provider
    @impl true
    def tools do
      for {name, read} <- [{"zone.read", true}, {"zone.set", false}] do
        %{
          name: name,
          description: name,
          permission: "account:manage",
          read_only: read,
          input_schema: %{
            "type" => "object",
            "properties" => %{"time_zone" => %{"type" => "string"}},
            "additionalProperties" => false
          }
        }
      end
    end

    @impl true
    def call("zone.read", _, scope), do: {:ok, %{"zone" => scope.account.time_zone}}

    def call("zone.set", args, scope) do
      send(self(), :provider_called)
      with {:ok, _} <- Accounts.update_account_settings(scope, args), do: {:ok, %{}}
    end
  end

  @behaviour Hooks.Provider
  @behaviour Hooks.Callback
  @behaviour Hooks.Observer

  @impl Hooks.Provider
  def handlers do
    for {key, kind} <- [
          {"webmcp.tools", :contribute},
          {"webmcp.call", :check},
          {"webmcp.write", :check},
          {"webmcp.write.completed", :emit}
        ] do
      %Handler{
        key: key,
        kind: kind,
        version: 1,
        id: "zone",
        callback: __MODULE__,
        mode: if(kind == :emit, do: :durable, else: :sync)
      }
    end
  end

  @impl Hooks.Callback
  def call(%{kind: :contribute}, %{}), do: {:ok, [%{"id" => "settings"}]}

  def call(%{kind: :check, key: key, context: ctx}, data) do
    send(self(), {key, ctx.account_id, data})

    case Process.get(:veto) do
      ^key -> {:error, :private}
      :crash -> raise "private"
      _ -> :ok
    end
  end

  @impl Hooks.Observer
  def handle(event, _target) do
    send(self(), {:completed, event})
    :ok
  end

  defp runs do
    Repo.all(from r in PgFlow.Schema.Run, where: r.flow_slug == "hooks_deliver")
  end

  setup do
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    put_env_on_exit(:goodbase, WebMCP, enabled: true, writes_enabled: true)

    put_env_on_exit(:goodbase, CatalogContributions,
      entries: %{"webmcp.tools" => %{"settings" => Settings}}
    )

    put_env_on_exit(:goodbase, Hooks,
      providers: [__MODULE__],
      delivery: {Hooks.DeliveryAdapter, []}
    )

    :ok = Hooks.validate!()
    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :owner)
    %{scope: account_scope_fixture(user, account), account: account}
  end

  test "boot validates contributions before replacing the published runtime" do
    published = Hooks.runtime()
    put_env_on_exit(:goodbase, :extra_webmcp_components, settings: Settings)
    assert_raise ArgumentError, ~r/overlaps/, &Hooks.validate!/0
    assert Hooks.runtime() == published
  end

  test "contributed tools require page access and an accepted check", %{scope: scope} do
    assert %{"tools" => [%{"name" => "zone.read"}]} = WebMCP.list(scope, ["zone.read"])
    assert WebMCP.call(scope, [], "zone.read", %{})["error"] == "unavailable"
    refute_received {"webmcp.call", _, _}
    Process.put(:veto, "webmcp.call")
    assert WebMCP.call(scope, ["zone.read"], "zone.read", %{})["error"] == "unavailable"
    assert_received {"webmcp.call", _, %{"tool" => "zone.read"}}
    Process.put(:veto, :crash)

    assert WebMCP.call(scope, ["zone.read"], "zone.read", %{}) == %{
             "ok" => false,
             "error" => "unavailable"
           }
  end

  test "policy is checked again at confirmation and either veto blocks the write", %{scope: scope} do
    for key <- ["webmcp.call", "webmcp.write"] do
      pending = propose(scope)
      Process.put(:veto, key)
      assert WebMCP.confirm(scope, ["zone.set"], pending)["error"] == "unavailable"
      Process.delete(:veto)
      refute_received :provider_called
      refute_received {:completed, _}
    end
  end

  test "only committed changes publish a redacted event and refresh", %{
    scope: scope,
    account: account
  } do
    id = account.id
    Phoenix.PubSub.subscribe(GoodBase.PubSub, GoodBase.Authorization.permissions_topic(id))
    pending = propose(scope)
    expect(PgFlow, :enqueue, fn _, _ -> {:error, :private} end)
    assert WebMCP.confirm(scope, ["zone.set"], pending)["error"] == "failed"
    assert_received :provider_called
    refute_received {:permissions_changed, _}
    assert Accounts.get_account(id).time_zone == account.time_zone
    assert Repo.aggregate("webmcp_writes", :count) == 0
    assert runs() == []

    assert {:ok, _} =
             Repo.transaction(fn ->
               assert WebMCP.confirm(scope, ["zone.set"], pending)["ok"]
               refute_received {:completed, _}
               refute_received {:permissions_changed, _}
             end)

    assert_received {:permissions_changed, ^id}
    assert [run] = runs()

    assert %{"outcome" => "ok"} =
             Hooks.DeliverJob.run(run.input, %{run_id: run.run_id, attempt: 1}, Hooks.runtime())

    assert_received {:completed, %{account_id: ^id, key: "webmcp.write.completed", data: data}}
    assert data == %{"tool" => "zone.set", "write_id" => pending.id}
    assert Accounts.get_account(id).time_zone == "Asia/Tokyo"
    refute WebMCP.confirm(scope, ["zone.set"], pending)["ok"]
    assert [_] = runs()
    refute_received {:completed, _}
  end

  defp propose(scope) do
    {%{"ok" => true}, pending} =
      WebMCP.request(scope, [], ["zone.set"], "zone.set", %{"time_zone" => "Asia/Tokyo"})

    assert_received {"webmcp.call", _, data}
    assert data == %{"tool" => "zone.set", "read_only" => false}
    pending
  end
end
