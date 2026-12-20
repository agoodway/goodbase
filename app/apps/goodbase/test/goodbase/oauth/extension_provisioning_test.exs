defmodule GoodBase.Oauth.ExtensionProvisioningTest do
  use GoodBase.DataCase, async: false

  @moduletag :oauth

  import GoodBase.OauthHelpers, only: [put_oauth_env: 1]

  alias Boruta.Ecto.Client
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Provisioning

  test "provisions one public extension client and matches only its exact identity callback" do
    id = Ecto.UUID.generate()
    callback = "https://abcdefghijklmnopabcdefghijklmnop.chromiumapp.org/"
    other_callback = "https://bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.chromiumapp.org/"

    put_oauth_env(
      provision_local_client: true,
      spa_clients: [%{id: id, name: "Browser extension", redirect_uris: [callback]}]
    )

    assert :ok = Provisioning.provision()
    assert :ok = Provisioning.provision()

    assert [client] = Repo.all(from c in Client, where: ^callback in c.redirect_uris)
    assert client.id == id
    assert Oauth.spa_client?(client)
    refute client.confidential
    assert client.pkce
    assert client.redirect_uris == [callback]
    assert Oauth.redirect_matches_client?(client, callback)
    refute Oauth.redirect_matches_client?(client, other_callback)
    refute Oauth.redirect_matches_client?(client, callback <> "auth/callback")
    assert Repo.get!(Client, Oauth.spa_client_id()).redirect_uris == [Oauth.spa_redirect_uri()]
  end
end
