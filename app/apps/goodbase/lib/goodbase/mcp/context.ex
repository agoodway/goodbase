defmodule GoodBase.MCP.Context do
  @moduledoc """
  Who an MCP request acts for, and the scopes its token was granted.

  The scope is a member's account scope, a superadmin's scope without an
  account on the admin server, or a service account's scope. A service account
  has no `user` and no `account_user`, so a tool that accepts one must not read
  them: use `GoodBase.Accounts.Scope.principal/1` to name the caller.

  The MCP endpoint builds one for every request and hands it to the server as
  the request's application context. A tool handler passes `current().scope`
  to the same context functions the dashboard calls.
  """

  alias Arbor.MCP.Server.Context, as: RequestContext
  alias GoodBase.Accounts.Scope

  @enforce_keys [:scope]
  defstruct [:scope, oauth_scopes: []]

  @type t :: %__MODULE__{scope: Scope.t(), oauth_scopes: [String.t()]}

  @doc """
  Reads the `GoodBase.MCP.Context` the MCP endpoint attached to the request
  being handled.

  Raises when called outside an MCP request, for example from a process a tool
  spawned: the request context is not inherited.
  """
  @spec current() :: t()
  def current do
    case RequestContext.current() do
      %{application_context: %__MODULE__{} = context} ->
        context

      _other ->
        raise "GoodBase.MCP.Context.current/0 was called outside an MCP request"
    end
  end
end
