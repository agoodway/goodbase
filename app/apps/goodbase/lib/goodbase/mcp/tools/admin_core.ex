defmodule GoodBase.MCP.Tools.AdminCore do
  @moduledoc """
  Tools every admin `GoodBase.MCP.Server` exposes, whatever components the
  user app adds, so a client can always check which superadmin this
  connection acts for. `GoodBase.MCP.Server` prepends this module when
  `admin: true` is set.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.MCP.{Context, Result}

  access "whoami", scope: :read, superadmin: true

  tool "whoami", "Show which superadmin this connection acts for, and its OAuth scopes" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      %Context{scope: %{user: user}, oauth_scopes: oauth_scopes} = Context.current()

      result =
        Result.ok(%{
          email: user.email,
          superadmin: user.superadmin,
          scopes: oauth_scopes
        })

      {:ok, result, state}
    end)
  end
end
