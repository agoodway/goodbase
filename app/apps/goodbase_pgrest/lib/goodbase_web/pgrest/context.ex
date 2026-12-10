defmodule GoodBase.PgRestWeb.Context do
  @moduledoc """
  Default `context_builder` and `anonymous?` callbacks for `PgRest.Plug`.

  Exposes Goodbase's authenticated assigns (`:scope`, `:account`, `:user`,
  `:account_user`, `:api_key`) under keys that do not collide with PgRest's
  reserved context keys, and treats a request as anonymous only when `:scope`
  is absent so authenticated authorization denials return `403` rather than
  `401`.
  """

  @doc "Builds the PgRest request context map from `conn.assigns`."
  @spec build(Plug.Conn.t(), map()) :: map()
  def build(conn, _opts) do
    %{
      scope: conn.assigns[:current_scope],
      account: conn.assigns[:current_account],
      user: conn.assigns[:current_user],
      account_user: conn.assigns[:current_account_user],
      api_key: conn.assigns[:current_api_key]
    }
  end

  @doc "Returns `true` when the request has no authenticated Goodbase scope."
  @spec anonymous?(Plug.Conn.t(), map()) :: boolean()
  def anonymous?(_conn, context), do: is_nil(context[:scope])
end
