defmodule GoodBaseWeb.ApiSocket do
  @moduledoc """
  Phoenix Channels socket for `/api/v1/socket`.

  Only a signed-in user may open a socket. Clients exchange an OAuth 2.1 access
  token for a short-lived `Phoenix.Token` via `POST /api/v1/socket_token`, then
  pass `%{"token" => token}` when opening the WebSocket. Service accounts and
  admin API keys cannot. Live DB state is re-checked on connect so a revoked
  grant cannot establish a socket.

  Revoking an OAuth grant broadcasts `"disconnect"` to
  `"api_socket:oauth:<grant_id>:<generation>"`, targeting active connections.
  Delivery is best effort. Recheck before sensitive pushes.
  """
  use Phoenix.Socket

  alias GoodBase.{Accounts, Authorization, Oauth}
  alias GoodBase.Accounts.{Account, Scope}

  @token_salt "api_socket"
  @token_ttl_seconds 60

  channel "notifications:*", GoodBaseWeb.NotificationsChannel
  channel "app:*", GoodBaseWeb.AppChannel

  @doc "Lifetime in seconds for short-lived socket handshake tokens."
  @spec token_ttl_seconds() :: pos_integer()
  def token_ttl_seconds, do: @token_ttl_seconds

  @doc "Signs a short-lived socket handshake token for `/api/v1/socket`."
  @spec sign_token(map()) :: String.t()
  def sign_token(payload) when is_map(payload) do
    Phoenix.Token.sign(GoodBaseWeb.Endpoint, @token_salt, payload)
  end

  @impl true
  def connect(%{"token" => token}, socket, _connect_info) when is_binary(token) do
    case Phoenix.Token.verify(GoodBaseWeb.Endpoint, @token_salt, token,
           max_age: @token_ttl_seconds
         ) do
      {:ok, payload} -> authenticate_payload(payload, socket)
      {:error, _reason} -> :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket) do
    case socket.assigns[:socket_auth] do
      {:oauth, _, _} ->
        proof = socket.assigns.oauth_proof
        "api_socket:oauth:#{proof.grant_id}:#{proof.generation}"

      _ ->
        nil
    end
  end

  @doc "Reloads credentials, membership and permission before a channel join or sensitive push."
  def authorize_account(socket, id, permission) do
    with {:ok, scope} <- live_scope(socket.assigns, id),
         true <-
           is_nil(permission) or match?({:ok, _}, Authorization.authorize(scope, permission)) do
      {:ok, scope}
    else
      {:error, reason} when reason in [:unavailable, :insufficient_scope] -> {:error, reason}
      _ -> {:error, :not_found}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp live_scope(
         %{
           socket_auth: {:oauth, uid, cid},
           oauth_proof: %{user_id: uid, client_id: cid} = proof,
           bound_account_id: nil
         },
         id
       ) do
    with {:ok, user} <- Oauth.GrantLifecycle.verify(proof, ["api:read"]),
         %Account{status: :active} = account <- Accounts.get_account(id) do
      Authorization.load_scope(Scope.for_user(user), account)
    end
  end

  defp live_scope(_, _), do: :error

  defp authenticate_payload(%{v: 2, auth: :oauth, proof: proof} = payload, socket)
       when map_size(payload) == 3 do
    with {:ok, user} <- Oauth.GrantLifecycle.verify(proof, ["api:read"]) do
      {:ok,
       socket
       |> assign(:current_user, user)
       |> assign(:current_scope, Scope.for_user(user))
       |> assign(:socket_auth, {:oauth, user.id, proof.client_id})
       |> assign(:oauth_proof, proof)
       |> assign(:scopes, proof.scopes)
       |> assign(:bound_account_id, nil)}
    else
      _ -> :error
    end
  end

  defp authenticate_payload(_payload, _socket), do: :error
end
