defmodule GoodBase.MCP.Tools.Core do
  @moduledoc """
  Tools every `GoodBase.MCP.Server` exposes, whatever the user app adds, so
  a client can always check who a connection acts for and in which account.
  `GoodBase.MCP.Server` prepends this module to the server's components.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.MCP.{Context, Result}

  access "whoami", scope: :read, permission: nil, service_account: true

  tool "whoami",
       "Show which user or service account, and which account, this connection acts for, and its OAuth scopes" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      %Context{scope: %{account: account} = scope, oauth_scopes: oauth_scopes} =
        Context.current()

      result =
        Result.ok(%{
          principal_kind: if(scope.service_account, do: "service_account", else: "user"),
          email: scope.user && scope.user.email,
          service_account: scope.service_account && Map.take(scope.service_account, [:id, :name]),
          time_zone: GoodBase.TimeZone.effective(scope),
          account: %{name: account.name, slug: account.slug, time_zone: account.time_zone},
          scopes: oauth_scopes
        })

      {:ok, result, state}
    end)
  end
end
