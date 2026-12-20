defmodule GoodBaseWeb.GrantRaceTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import GoodBase.AccountsFixtures
  import GoodBaseWeb.OauthFlow
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Oauth, Repo}
  alias GoodBase.Oauth.{Consent, Grants, Provisioning, TokenResource}

  @moduletag :oauth
  @endpoint GoodBaseWeb.Endpoint

  test "separate connections serialize rotations and bulk withdrawal includes the winner" do
    Sandbox.unboxed_run(Repo, fn ->
      :ok = Provisioning.provision()
      user = user_fixture()

      try do
        client = Oauth.spa_client_id()
        Consent.grant!(user, client, Oauth.api_scopes(), Oauth.api_url())
        {verifier, challenge} = pkce_pair()

        code =
          user
          |> authorize(api_authorize_params(%{"code_challenge" => challenge}))
          |> code_from_redirect()

        tokens =
          post(build_conn(), "/oauth/token", %{
            "grant_type" => "authorization_code",
            "code" => code,
            "redirect_uri" => Oauth.spa_redirect_uri(),
            "client_id" => client,
            "code_verifier" => verifier,
            "resource" => Oauth.api_url()
          })
          |> json_response(200)

        pair = race([fn -> rotate(tokens) end, fn -> rotate(tokens) end])
        assert [200, 400] == Enum.sort(Enum.map(pair, & &1.status))
        winner = Enum.find(pair, &(&1.status == 200)) |> json_response(200)

        assert [response, :ok] =
                 race([
                   fn -> rotate(winner) end,
                   fn -> Grants.revoke_api(Scope.for_user(user), client) end
                 ])

        assert response.status in [200, 400]
        refute TokenResource.active_grant?(user.id, client, Oauth.api_url())
        assert rotate(winner).status == 400
        if response.status == 200, do: assert(rotate(json_response(response, 200)).status == 400)
      after
        Repo.query!("DELETE FROM oauth_tokens WHERE sub=$1", [user.id])

        for table <- ~w(oauth_api_grants oauth_api_revisions oauth_consents) do
          Repo.query!("DELETE FROM #{table} WHERE user_id=$1", [Ecto.UUID.dump!(user.id)])
        end

        Repo.delete!(user)
      end
    end)
  end

  defp rotate(tokens) do
    post(build_conn(), "/oauth/token", %{
      "grant_type" => "refresh_token",
      "client_id" => Oauth.spa_client_id(),
      "resource" => Oauth.api_url(),
      "refresh_token" => tokens["refresh_token"]
    })
  end

  defp race(actions) do
    parent = self()

    tasks = Enum.map(actions, &start_racer(parent, &1))

    for _ <- tasks, do: assert_receive({:ready, _}, 5000)
    Enum.each(tasks, &send(&1.pid, :go))
    Task.await_many(tasks, 10_000)
  end

  defp start_racer(parent, action) do
    Task.async(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        send(parent, {:ready, self()})

        receive do
          :go -> action.()
        end
      end)
    end)
  end
end
