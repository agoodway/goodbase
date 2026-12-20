defmodule GoodBaseWeb.WebMCP.LiveTest do
  use GoodBaseWeb.ConnCase, async: false
  import GoodBase.{AccountsFixtures, TestEnv}
  import Phoenix.LiveViewTest
  alias GoodBase.{Authorization, Repo, WebMCP}

  @v Path.expand("../../../../goodbase/test/fixtures/webmcp/v1.json", __DIR__)
     |> File.read!()
     |> Jason.decode!()
  @call @v["call"]["input"]
  @invalid %{"ok" => false, "error" => "invalid"}

  defmodule Demo do
    alias GoodBaseWeb.WebMCP.LiveTest
    @behaviour GoodBase.WebMCP.Provider
    @impl true
    def tools do
      [d] = LiveTest.descriptors()

      [
        %{
          name: d["name"],
          description: d["description"],
          input_schema: d["inputSchema"],
          permission: "members:view",
          read_only: true
        },
        %{
          name: "demo.save",
          description: "Save label",
          input_schema: d["inputSchema"],
          permission: "account:manage",
          read_only: false
        }
      ]
    end

    @impl true
    def call("demo.save", %{"q" => q}, scope) do
      send(Application.fetch_env!(:goodbase, __MODULE__), {:saved, q, scope.account.id})

      if q == "fail" do
        scope.account |> Ecto.Changeset.change(name: "Rollback") |> Repo.update!()
        {:error, :invalid}
      else
        {:ok, %{}}
      end
    end

    def call("demo.search", %{"q" => q}, scope) do
      send(Application.fetch_env!(:goodbase, __MODULE__), {:called, scope.account_user.id})
      {:ok, %{"items" => [%{"id" => "1", "label" => q}]}}
    end
  end

  def descriptors, do: @v["list"]["reply"]["tools"]

  setup :register_and_log_in_user

  setup %{conn: conn, user: user} = context do
    put_env_on_exit(:goodbase, WebMCP, enabled: true)
    put_env_on_exit(:goodbase, :extra_webmcp_components, demo: Demo)
    put_env_on_exit(:goodbase, Demo, self())
    account = account_fixture()
    membership = account_user_fixture(user, account, :owner)

    session = %{
      "account" => account,
      "writes" => Map.get(context, :writes, []),
      "impersonating" => context[:impersonating],
      "allowed" => Map.get(context, :allowed, ["demo.search"])
    }

    {:ok, view, _} = live_isolated(conn, GoodBaseWeb.WebMCPLive, session: session)
    %{account: account, membership: membership, view: view}
  end

  test "acknowledges discovery and calls until membership is revoked", %{
    view: view,
    membership: membership
  } do
    assert list(view) == @v["list"]["reply"]
    assert call(view) == @v["call"]["reply"]
    id = membership.id
    assert_received {:called, ^id}
    Repo.delete!(membership)
    assert_unavailable(view)
    render_hook(view, "ping", %{})
    assert_reply view, %{"pong" => true}
  end

  test "reloads permissions on a connected socket", %{view: view, account: account} do
    assert list(view) == @v["list"]["reply"]
    {:ok, _} = Authorization.set_account_permissions(account, :custom, [])
    assert_unavailable(view)
  end

  @tag impersonating: true
  test("denies impersonation", %{view: view}, do: assert_unavailable(view))

  @tag allowed: []
  test("enforces the page allowlist", %{view: view}, do: assert_unavailable(view))

  test "respects disablement", %{view: view} do
    Application.put_env(:goodbase, WebMCP, enabled: false)
    assert_unavailable(view)
  end

  test "rejects malformed or spoofed payloads before dispatch", %{view: view} do
    foreign = account_fixture()
    assert list(view, %{"account_id" => foreign.id}) == %{"tools" => []}
    assert call(view, @v["invalid"]) == @invalid
    assert call(view, Map.delete(@call, "args")) == @invalid
    assert call(view, Map.put(@call, "account_id", foreign.id)) == @invalid
    assert call(view, put_in(@call, ["args", "account_id"], foreign.id)) == @invalid
    assert call(view, @v["denied"]) == %{"ok" => false, "error" => "unavailable"}
    refute_received {:called, _}
  end

  @save %{"name" => "demo.save", "args" => %{"q" => "Ada"}}

  @tag allowed: ["demo.save"]
  test "read allowlist cannot expose writes", %{view: view} do
    enable_writes()
    assert list(view) == %{"tools" => []}
    assert call(view, @save)["error"] == "unavailable"
    refute_received {:saved, _, _}
  end

  @tag writes: ["demo.save"]
  test "review binds exact values and commits once", %{view: view, account: account} do
    assert call(view, @save)["error"] == "unavailable"
    enable_writes()
    assert Enum.any?(list(view)["tools"], &(&1["name"] == "demo.save"))
    assert call(view, put_in(@save, ["args", "q"], 1)) == @invalid
    assert call(view, @save) == %{"ok" => true, "data" => %{"status" => "pending_confirmation"}}
    assert render(view) =~ "Ada"
    assert call(view, put_in(@save, ["args", "q"], "Other"))["error"] == "unavailable"
    refute_received {:saved, _, _}
    token = review_token(view)
    render_hook(view, "webmcp:confirm", %{"token" => "wrong"})
    refute_received {:saved, _, _}
    assert view |> form("#webmcp-review") |> render_submit() =~ "Submitted"
    id = account.id
    assert_received {:saved, "Ada", ^id}
    render_hook(view, "webmcp:confirm", %{"token" => token})
    refute_received {:saved, _, _}
    assert Repo.aggregate("webmcp_writes", :count) == 1
  end

  @tag writes: ["demo.save"]
  test "cancellation, failure and membership revocation leave no receipt", %{
    view: view,
    account: account,
    membership: membership
  } do
    enable_writes()
    call(view, @save)
    view |> element("#webmcp-cancel") |> render_click()
    refute has_element?(view, "#webmcp-review")
    call(view, put_in(@save, ["args", "q"], "fail"))
    view |> form("#webmcp-review") |> render_submit()
    assert_received {:saved, "fail", _}
    assert GoodBase.Accounts.get_account(account.id).name == account.name
    call(view, @save)
    Repo.delete!(membership)
    view |> form("#webmcp-review") |> render_submit()
    refute_received {:saved, _, _}
    assert Repo.aggregate("webmcp_writes", :count) == 0
  end

  @tag writes: ["demo.save"]
  test "confirmation checks current configuration and permission", %{view: view, account: account} do
    enable_writes()
    call(view, @save)
    Application.put_env(:goodbase, WebMCP, enabled: true, writes_enabled: false)
    view |> form("#webmcp-review") |> render_submit()
    refute_received {:saved, _, _}

    enable_writes()
    call(view, @save)
    {:ok, _} = Authorization.set_account_permissions(account, :custom, [])
    view |> form("#webmcp-review") |> render_submit()
    refute_received {:saved, _, _}
  end

  defp enable_writes,
    do: Application.put_env(:goodbase, WebMCP, enabled: true, writes_enabled: true)

  defp review_token(view) do
    [_, token] = Regex.run(~r/name="token" value="([^"]+)"/, render(view))
    token
  end

  defp assert_unavailable(view) do
    assert call(view) == %{"ok" => false, "error" => "unavailable"}
    assert list(view) == %{"tools" => []}
    refute_received {:called, _}
  end

  defp list(view, input \\ @v["list"]["input"]), do: event(view, @v["list"]["event"], input)
  defp call(view, input \\ @call), do: event(view, @v["call"]["event"], input)

  defp event(view, name, input) do
    render_hook(view, name, input)
    assert_reply view, reply
    reply
  end
end
