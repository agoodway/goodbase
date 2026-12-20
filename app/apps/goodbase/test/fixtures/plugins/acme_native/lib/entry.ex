defmodule AcmeNative.Entry do
  @moduledoc false
  def manifest,
    do: %{AcmeNative.Plugin.manifest() | "schema" => %{"prefix" => "acme_native", "target" => 1}}

  defdelegate handle(id, ctx, data, service), to: AcmeNative.Plugin

  def registrations do
    AcmeNative.Browser.registrations() ++
      AcmeNative.Browser.assets() ++
      [
        %{
          kind: :api_router,
          key: "api",
          capability: "browse",
          options: %{module: AcmeNative.Router, prefix: "/api/v1/native"}
        },
        %{
          kind: :channel,
          key: "events",
          capability: "browse",
          options: %{module: AcmeNative.Channel, namespace: "native"}
        },
        %{
          kind: :mcp_component,
          key: "tools",
          capability: "browse",
          options: %{module: AcmeNative.Tools}
        },
        %{
          kind: :runtime,
          key: "worker",
          capability: nil,
          options: %{supervisor: AcmeNative.Worker, scope: :node}
        },
        %{
          kind: :settings,
          key: "settings",
          capability: nil,
          options: %{version: 1, fields: %{"active" => %{"type" => "boolean"}}}
        }
      ]
  end
end

defmodule AcmeNative.Worker do
  @moduledoc false
  use Agent
  def start_link(context), do: Agent.start_link(fn -> context end, name: __MODULE__)
  def run(ref), do: Agent.get(__MODULE__, fn ctx -> ctx.execute.(ref, fn -> :done end) end)
end

defmodule AcmeNative.Tools do
  @moduledoc false
  use GoodBase.MCP.Tools
  alias GoodBase.MCP.Result
  access("native_read", scope: :read, permission: "plugins:view")

  tool "native_read", "Native read" do
    run(fn _, state -> {:ok, Result.ok(%{}), state} end)
  end
end

defmodule AcmeNative.Channel do
  @moduledoc false
  use Phoenix.Channel
  def permission, do: "plugins:view"
  def outbound_events, do: ["changed"]
  @impl true
  def join(_, _, socket), do: {:ok, socket}
end

defmodule AcmeNative.Controller do
  @moduledoc false
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess
  access(:show, scope: :read, permission: "plugins:view")

  operation(:show,
    operation_id: "nativeAccount",
    summary: "Read native account",
    "x-goodbase": %{kind: "query", resource: "native_account", cache: %{persist: false}},
    responses: [
      ok:
        {"Account", "application/json",
         %OpenApiSpex.Schema{
           type: :object,
           required: [:account_id],
           properties: %{account_id: %OpenApiSpex.Schema{type: :string}}
         }}
    ]
  )

  def show(conn, _), do: json(conn, %{account_id: conn.assigns.current_scope.account.id})
end

defmodule AcmeNative.Router do
  @moduledoc false
  use GoodBaseWeb.ApiRouter

  scope "/api/v1/native" do
    pipe_through(:api_authenticated)
    get("/", AcmeNative.Controller, :show)
  end
end
