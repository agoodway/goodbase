true = Mix.env() == :test

defmodule Demo.Search do
  @behaviour GoodBase.WebMCP.Provider
  @impl true
  def tools do
    [tool] =
      File.read!("apps/goodbase/test/fixtures/webmcp/v1.json")
      |> Jason.decode!()
      |> get_in(["list", "reply", "tools"])

    [
      %{
        name: tool["name"],
        description: tool["description"],
        input_schema: tool["inputSchema"],
        permission: "members:view",
        read_only: true
      },
      %{
        name: "demo.set_zone",
        description: "Change account time zone",
        permission: "account:manage",
        read_only: false,
        input_schema: %{
          "type" => "object",
          "properties" => %{"time_zone" => %{"type" => "string", "maxLength" => 60}},
          "required" => ["time_zone"],
          "additionalProperties" => false
        }
      }
    ]
  end

  @impl true
  def call("demo.set_zone", args, scope) do
    case GoodBase.Accounts.update_account_settings(scope, args) do
      {:ok, _} -> {:ok, %{}}
      {:error, _} -> {:error, :invalid}
    end
  end

  def call("demo.search", %{"q" => q}, scope) do
    items =
      for member <- GoodBase.Accounts.list_account_members(scope.account.id),
          member.user.email == "ada@example.com",
          String.contains?("Ada", q),
          do: %{"id" => to_string(member.id), "label" => "Ada"}

    {:ok, %{"items" => items}}
  end
end

defmodule Demo.Extension do
  @behaviour GoodBase.Hooks.Provider
  @behaviour GoodBase.Hooks.Callback

  @impl true
  def handlers do
    [
      %GoodBase.Hooks.Handler{
        key: "webmcp.tools",
        kind: :contribute,
        id: "directory",
        version: 1,
        callback: __MODULE__
      }
    ]
  end

  @impl true
  def call(%{key: "webmcp.tools"}, %{}), do: {:ok, [%{"id" => "directory"}]}
end

defmodule Demo.DirectoryLive do
  use GoodBaseWeb, :live_view
  @impl true
  def mount(_, _, socket) do
    socket =
      assign(socket,
        page_title: "Directory",
        active_nav: :directory,
        status: "",
        other: Application.fetch_env!(:goodbase_web, :demo_other)
      )

    writes = if socket.assigns.live_action == :settings, do: ["demo.set_zone"], else: []
    {:ok, GoodBaseWeb.WebMCP.Live.attach(socket, ["demo.search"], writes: writes)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id="directory" phx-hook="GoodBaseWebMCP" data-webmcp-key={@current_account.id}>
      <GoodBaseWeb.WebMCP.Live.review pending={@webmcp_review} />
      <.button id="switch" navigate={@other}>Switch</.button>
      <.button id="leave" navigate={"/dashboard/accounts/#{@current_account.slug}/done"}>Leave</.button>
      <.button id="ping" phx-click="ping">Ping</.button>
      <.button id="disable" phx-click="disable">Disable</.button>
      <.button id="revoke" phx-click="revoke">Revoke</.button>
      <ul :if={@live_action == :local} id="names" phx-hook="DirectoryFilter" phx-update="ignore">
        <li>Ada</li>
        <li>Grace</li>
      </ul>
      <output>{@status}</output>
    </section>
    """
  end

  @impl true
  def handle_event("revoke", _, socket) do
    GoodBase.Repo.delete!(socket.assigns.current_scope.account_user)
    {:noreply, assign(socket, :status, "revoked")}
  end

  def handle_event("disable", _, socket) do
    Application.put_env(:goodbase, GoodBase.WebMCP, enabled: false)
    {:noreply, assign(socket, :status, "disabled")}
  end

  def handle_event("ping", _, socket), do: {:noreply, assign(socket, :status, "pong")}
end

defmodule Demo.DoneLive do
  use GoodBaseWeb, :live_view
  @impl true
  def render(assigns) do
    ~H"""
    <p id="done">Done</p>
    """
  end
end

defmodule Demo.Router do
  use GoodBaseWeb.BrowserRouter

  account_scope Demo do
    live("/directory", DirectoryLive, :index)
    live("/settings-demo", DirectoryLive, :settings)
    live("/local", DirectoryLive, :local)
    live("/done", DoneLive, :index)
  end
end

alias GoodBaseWeb.Endpoint
import ExUnit.Assertions
import GoodBase.AccountsFixtures
Application.put_env(:phoenix, :filter_parameters, ["password", "secret", "token", "code", "args"])
Application.put_env(:goodbase_web, :browser_router, Demo.Router)
Application.put_env(:goodbase, GoodBase.WebMCP, enabled: true, writes_enabled: true)

Application.put_env(:goodbase, GoodBase.CatalogContributions,
  entries: %{"webmcp.tools" => %{"directory" => Demo.Search}}
)

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_hook_providers, demo: Demo.Extension)
config = Application.fetch_env!(:goodbase_web, Endpoint)

Application.put_env(
  :goodbase_web,
  Endpoint,
  Keyword.merge(config, server: true, http: [ip: {127, 0, 0, 1}, port: 0])
)

[bundle] = System.argv()
tmp = Path.dirname(bundle)
profile = Application.fetch_env!(:esbuild, :goodbase_web)
assets = Path.join(tmp, "assets")
File.mkdir_p!(assets)
File.cp_r!(Path.join(profile[:cd], "js"), Path.join(assets, "js"))
File.cp_r!(Path.join(profile[:cd], "vendor"), Path.join(assets, "vendor"))

generated = Path.join(profile[:cd], "generated")

if File.dir?(generated) do
  File.cp_r!(generated, Path.join(assets, "generated"))
else
  File.mkdir_p!(Path.join(assets, "generated"))
  File.write!(Path.join(assets, "generated/hooks.js"), "export {};\n")
  File.write!(Path.join(assets, "generated/plugins.css"), "")
end

File.cp!(Path.join(__DIR__, "user_app.js"), Path.join(assets, "js/user_app.js"))
Application.put_env(:esbuild, :demo, Keyword.put(profile, :cd, assets))
0 = Esbuild.run(:demo, ["--outdir=.."])

Mix.Task.run("app.start")
{:ok, {_, port}} = Endpoint.server_info(:http)
owner = Ecto.Adapters.SQL.Sandbox.start_owner!(GoodBase.Repo, shared: true)

try do
  user = user_fixture() |> set_password()
  a = account_fixture()
  b = account_fixture()
  account_user_fixture(user, a, :owner)
  account_user_fixture(user, b, :owner)
  ada = account_user_fixture(user_fixture(%{email: "ada@example.com"}), a)
  path = fn account -> "/dashboard/accounts/#{account.slug}/directory" end
  Application.put_env(:goodbase_web, :demo_other, path.(b))

  demo = %{
    url: "http://localhost:#{port}",
    email: user.email,
    password: valid_user_password(),
    a: path.(a),
    b: path.(b),
    slug: a.slug,
    id: to_string(ada.id)
  }

  ExUnit.start(autorun: false)
  Logger.put_module_level(Phoenix.LiveView.Logger, :debug)

  log =
    ExUnit.CaptureLog.capture_log([level: :debug], fn ->
      {_, 0} =
        System.cmd("node", [Path.join(__DIR__, "check.mjs"), bundle, Path.join(tmp, "app.js")],
          env: [{"DEMO", Jason.encode!(demo)}],
          into: IO.stream()
        )
    end)

  assert GoodBase.Accounts.get_account(a.id).time_zone == "Asia/Tokyo"
  assert GoodBase.Accounts.get_account(b.id).time_zone == b.time_zone
  assert GoodBase.Repo.aggregate("webmcp_writes", :count) == 1

  calls =
    Regex.scan(~r/HANDLE EVENT "webmcp:call" in Demo\.DirectoryLive\s+Parameters: (.*)/, log)

  assert calls != []
  assert Enum.all?(calls, fn [_, params] -> params =~ ~s("args" => "[FILTERED]") end)
  refute String.contains?(log, ~s("q" => "Ada"))
  IO.puts("LiveView debug log argument filtering passed")
after
  Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
end
