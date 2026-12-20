defmodule GoodBaseWeb.AuthRedirects do
  @moduledoc """
  Authentication destinations. Configure `:auth_redirects` with a module using
  this behaviour or a keyword list of local paths keyed by `:signed_in`,
  `:signed_out` and `:no_accounts`.
  """
  @doc "Default destination after login if the session has no return path."
  @callback signed_in_path(Plug.Conn.t()) :: String.t()
  @doc "Destination after sign-out."
  @callback signed_out_path(Plug.Conn.t()) :: String.t()
  @doc "Destination for a signed-in user without an active account."
  @callback no_accounts_path(Plug.Conn.t()) :: String.t()

  @doc "Includes the default destinations and allows individual overrides."
  defmacro __using__(_) do
    quote do
      @behaviour GoodBaseWeb.AuthRedirects
      @doc "Returns the default login destination."
      @impl true
      def signed_in_path(conn), do: GoodBaseWeb.AuthRedirects.default_signed_in_path(conn)
      @doc "Returns the default sign-out destination."
      @impl true
      def signed_out_path(_conn), do: "/"
      @doc "Returns the default destination without an account."
      @impl true
      def no_accounts_path(_conn), do: "/"
      defoverridable signed_in_path: 1, signed_out_path: 1, no_accounts_path: 1
    end
  end

  @doc false
  def default_signed_in_path(%Plug.Conn{
        assigns: %{current_scope: %{user: %GoodBase.Accounts.User{}}}
      }),
      do: "/users/settings"

  def default_signed_in_path(_), do: "/"

  @doc "Resolves a local redirect for the current request."
  @spec path(Plug.Conn.t(), :signed_in | :signed_out | :no_accounts) :: String.t()
  def path(conn, key) do
    case Application.get_env(:goodbase_web, :auth_redirects, []) do
      opts when is_list(opts) ->
        Keyword.get(opts, key, if(key == :signed_in, do: default_signed_in_path(conn), else: "/"))

      module ->
        case key do
          :signed_in -> module.signed_in_path(conn)
          :signed_out -> module.signed_out_path(conn)
          :no_accounts -> module.no_accounts_path(conn)
        end
    end
  end
end
