defmodule GoodBaseWeb.MCPExtensibilityTest do
  use GoodBaseWeb.MCPCase, async: false
  alias GoodBase.MCPEnv
  setup :setup_mcp_account

  defmodule Content do
    use GoodBase.MCP.Tools
    access("prompt:summary", kind: :prompt, scope: :read, permission: nil)

    prompt "summary", "Summary" do
      render(fn args, state -> {:ok, args["message"], state} end)
    end

    access("report://notes", kind: :resource, scope: :read, permission: nil)

    resource "report://notes", "Notes" do
      read(fn _, state -> {:ok, "notes", state} end)
    end

    access("report://notes/{id}", kind: :resource_template, scope: :read, permission: nil)

    resource_template "report://notes/{id}", "Notes" do
      param(:id, :string)
      read(fn %{id: id}, state -> {:ok, "note #{id}", state} end)
    end
  end

  defmodule Middleware do
    def call(_, %{kind: :prompt} = req, next),
      do: next.(%{req | arguments: %{"message" => "Enriched"}})

    def call(_, req, next), do: next.(req)
  end

  test "HTTP requests use typed rules, dynamic middleware and the matching resource handler", %{
    mcp: mcp
  } do
    MCPEnv.put_mcp_servers(
      server: GoodBase.MCP.DefaultServer,
      components: [Content],
      middleware: [Middleware]
    )

    for {method, params, expected} <- [
          {"prompts/list", %{}, "summary"},
          {"prompts/get", %{"name" => "summary", "arguments" => %{}}, "Enriched"},
          {"resources/templates/list", %{}, "report://notes/{id}"},
          {"resources/read", %{"uri" => "report://notes/42"}, "note 42"}
        ] do
      response =
        post_mcp(build_conn(), mcp.account, mcp.token, request(17, method, params))
        |> json_response(200)

      assert inspect(response["result"]) =~ expected
    end
  end
end
