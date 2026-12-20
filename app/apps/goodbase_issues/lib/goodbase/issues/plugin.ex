defmodule GoodBase.Issues.Plugin do
  @moduledoc "Installation-wide error capture with independently selectable maintenance workers."

  alias GoodBase.{Issues, IssuesWeb}

  @doc "The host migrates the existing public tables through GoodBase.Repo."
  def manifest do
    %{
      "format" => 1,
      "id" => "goodbase.issues",
      "version" => to_string(Application.spec(:goodbase_issues, :vsn)),
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  @doc "Issues routes requests through Phoenix."
  def handle(_, _, _, _), do: {:error, :unavailable}

  @doc "Start capture on each node and let the shared supervisor reconcile workload selection."
  def registrations do
    [
      row(:settings_source, %{module: Issues.SettingsSource}),
      row(:workload_source, %{module: Issues.Workloads}),
      row(:runtime, %{scope: :node, startup: :required, supervisor: Issues.Supervisor}),
      row(:admin_router, %{module: IssuesWeb.Router, prefix: "/admin/errors"}),
      row(:admin_navigation, %{item: :errors, path: "/admin/errors", label: "Errors"}, "errors"),
      row(:pre_parser_plug, %{module: IssuesWeb.Plugs.Static, prefix: "/gi/js"}, "issues_static"),
      row(
        :pre_parser_plug,
        %{module: IssuesWeb.Plugs.BrowserErrorForward, prefix: "/gi/errors"},
        "issues_browser_errors"
      ),
      row(
        :root_head,
        %{module: IssuesWeb.Components, function: :browser_reporter_meta},
        "issues_browser_reporter"
      )
    ]
  end

  defp row(kind, options, key \\ "issues"),
    do: %{kind: kind, options: options, key: key, capability: nil}
end
