defmodule GoodBase.Oauth.CatalogExtensibilityTest do
  use GoodBase.DataCase, async: false
  import GoodBase.TestEnv
  alias GoodBase.Accounts.AdminApiKey
  alias GoodBase.Oauth
  alias GoodBase.ServiceAccounts.Credential
  @moduletag :oauth
  test "scope targets, custom protected resources and machine grants are bounded by config" do
    name = "reports:view"

    put_env_on_exit(:goodbase, :extra_oauth_scopes,
      disabled: false,
      reports: %{name: name, label: "Reports", targets: [:api, :service_credential]}
    )

    url = Oauth.issuer() <> "/reports"
    id = Ecto.UUID.generate()

    config =
      Keyword.merge(Application.fetch_env!(:goodbase, Oauth),
        resources: [%{key: :reports, path: "/reports", scopes: [name]}],
        confidential_clients: [
          %{id: id, secret: "test-machine-secret", scopes: [name], resource: url}
        ]
      )

    put_env_on_exit(:goodbase, Oauth, config)
    assert name in Credential.scopes()
    refute name in AdminApiKey.scopes()
    assert {:ok, :reports} = Oauth.fetch_resource(url)
    assert {:error, :invalid_scope} = Oauth.parse_scope("api:read", :reports)
    assert :ok = Oauth.Provisioning.provision()
    assert :ok = Oauth.Provisioning.provision()

    assert %Boruta.Ecto.Client{confidential: true, supported_grant_types: ["client_credentials"]} =
             Repo.get!(Boruta.Ecto.Client, id)
  end
end
