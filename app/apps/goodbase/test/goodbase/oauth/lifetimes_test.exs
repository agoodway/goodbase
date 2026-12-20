defmodule GoodBase.Oauth.LifetimesTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias Boruta.Ecto.Client
  alias GoodBase.{Oauth, Repo, TestEnv}
  alias GoodBase.Oauth.{Clients, Lifetimes, Provisioning, ServiceTokens}

  @moduletag :oauth

  defp put_lifetimes(opts) do
    env = Application.fetch_env!(:goodbase, Oauth)
    TestEnv.put_env_on_exit(:goodbase, Oauth, Keyword.merge(env, opts))
  end

  defp register do
    {:ok, client} =
      Oauth.register_dynamic_client(%{"redirect_uris" => ["http://127.0.0.1/lifetimes"]})

    Repo.get!(Client, client.id)
  end

  defp service_client do
    {credential, secret} =
      service_account_oauth_client_fixture(service_account_fixture(account_fixture()))

    {credential.oauth_client_id, secret}
  end

  test "people's access tokens last an hour and refresh tokens 30 days by default" do
    assert %{access_token_ttl: 3_600, refresh_token_ttl: 2_592_000} = register()
  end

  test "every kind of new client gets the configured lifetimes" do
    id = Ecto.UUID.generate()

    put_lifetimes(
      access_token_ttl_seconds: 600,
      refresh_token_ttl_seconds: 7_200,
      spa_clients: [%{id: id, name: "SPA", redirect_uris: ["https://app.example.com/callback"]}]
    )

    assert :ok = Provisioning.provision()

    {:ok, cimd} =
      Clients.upsert_cimd_client("https://client.example.com/oauth.json", %{
        "client_name" => "CIMD",
        "redirect_uris" => ["http://127.0.0.1/cimd"]
      })

    for client <- [register(), Repo.get!(Client, id), cimd] do
      assert %{access_token_ttl: 600, refresh_token_ttl: 7_200} = client
    end
  end

  test "provisioning updates existing clients and the cache, but not service accounts' clients" do
    client = register()
    {service_id, _} = service_client()
    assert %{access_token_ttl: 3_600} = Boruta.Ecto.Clients.get_client(client.id)

    put_lifetimes(access_token_ttl_seconds: 600, refresh_token_ttl_seconds: 7_200)
    assert :ok = Provisioning.provision()

    assert %{access_token_ttl: 600, refresh_token_ttl: 7_200} = Repo.reload!(client)
    assert %{access_token_ttl: 600} = Boruta.Ecto.Clients.get_client(client.id)
    assert Repo.get!(Client, service_id).access_token_ttl == 900
  end

  test "provisioning updates clients in a release task, where Boruta's cache is not running" do
    id = Ecto.UUID.generate()
    spa = %{id: id, name: "SPA", redirect_uris: ["https://app.example.com/callback"]}
    put_lifetimes(spa_clients: [spa])
    assert :ok = Provisioning.provision()

    on_exit(fn -> Supervisor.restart_child(Boruta.Supervisor, Boruta.Cache) end)
    :ok = Supervisor.terminate_child(Boruta.Supervisor, Boruta.Cache)

    put_lifetimes(access_token_ttl_seconds: 600, spa_clients: [%{spa | name: "Renamed"}])
    assert :ok = Provisioning.provision()
    assert %{name: "Renamed", access_token_ttl: 600} = Repo.get!(Client, id)
  end

  test "an existing service account client uses the current service lifetime" do
    {id, secret} = service_client()
    {:ok, credential} = ServiceTokens.authenticate(id, secret)
    put_lifetimes(service_token_ttl_seconds: 120)

    assert {:ok, %{expires_in: 120}} =
             ServiceTokens.issue(credential, Oauth.api_url(), "api:read")
  end

  test "invalid lifetimes stop boot and provisioning" do
    for {key, value} <- [
          access_token_ttl_seconds: 59,
          access_token_ttl_seconds: 86_401,
          access_token_ttl_seconds: "3600",
          service_token_ttl_seconds: 0,
          service_token_ttl_seconds: 86_401,
          refresh_token_ttl_seconds: 3_599,
          refresh_token_ttl_seconds: 2_592_001
        ] do
      put_lifetimes([{key, value}])
      assert_raise ArgumentError, ~r/#{key}/, &Lifetimes.validate!/0
      assert {:error, message} = Provisioning.provision()
      assert message =~ to_string(key)
      put_lifetimes(Keyword.delete(defaults(), key) ++ [{key, defaults()[key]}])
    end

    assert :ok = Lifetimes.validate!()
  end

  test "lifetimes are not checked while OAuth is off" do
    put_lifetimes(enabled: false, access_token_ttl_seconds: 0)
    assert :ok = Lifetimes.validate!()
  end

  defp defaults do
    [
      access_token_ttl_seconds: 3_600,
      refresh_token_ttl_seconds: 2_592_000,
      service_token_ttl_seconds: 900
    ]
  end
end
