defmodule GoodBase.MCP.Tools.Core do
  @moduledoc """
  Tools every `GoodBase.MCP.Server` exposes, whatever the user app adds, so
  a client can always check which user and account a connection acts for.
  `GoodBase.MCP.Server` prepends this module to the server's components.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.MCP.{Context, Result}

  access "whoami", scope: :read, permission: nil

  tool "whoami", "Show which user and account this connection acts for, and its OAuth scopes" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      %Context{scope: %{user: user, account: account} = scope, oauth_scopes: oauth_scopes} =
        Context.current()

      result =
        Result.ok(%{
          email: user.email,
          time_zone: GoodBase.TimeZone.effective(scope),
          account: %{name: account.name, slug: account.slug, time_zone: account.time_zone},
          scopes: oauth_scopes
        })

      {:ok, result, state}
    end)
  end
end
