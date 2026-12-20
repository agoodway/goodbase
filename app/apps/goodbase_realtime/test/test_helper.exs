ExUnit.start()

defmodule GoodBase.Realtime.TestSocket do
  @moduledoc false
  import Phoenix.ChannelTest
  alias GoodBase.{AccountsFixtures, Credentials, Oauth}
  alias GoodBaseWeb.ApiSocket
  @endpoint GoodBaseWeb.Endpoint

  @doc "Signs `user` in with OAuth. Returns `{connect result, grant proof}`."
  def connect_oauth(user, scopes \\ ["api:read"]) do
    {:ok, %{oauth_info: %{proof: proof}}} =
      user
      |> AccountsFixtures.oauth_access_token_fixture(scopes: scopes)
      |> Credentials.authenticate_bearer(channel: :api, resource: Oauth.api_url())

    token = ApiSocket.sign_token(%{v: 2, auth: :oauth, proof: proof})
    {connect(ApiSocket, %{"token" => token}), proof}
  end
end

Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)
