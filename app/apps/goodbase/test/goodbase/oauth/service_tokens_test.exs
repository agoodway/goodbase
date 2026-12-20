defmodule GoodBase.Oauth.ServiceTokensTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Accounts, Authorization, Oauth, Repo, ServiceAccounts, TestEnv}
  alias GoodBase.Oauth.{ServiceTokens, TokenResource}
  alias GoodBase.ServiceAccounts.Credentials

  @moduletag :oauth

  setup do
    account = account_fixture()
    service = service_account_fixture(account)
    {credential, secret} = service_account_oauth_client_fixture(service)
    %{account: account, service: service, credential: credential, secret: secret}
  end

  defp issue(ctx, scope \\ "api:read", resource \\ Oauth.api_url()) do
    with {:ok, credential} <-
           ServiceTokens.authenticate(ctx.credential.oauth_client_id, ctx.secret),
         do: ServiceTokens.issue(credential, resource, scope)
  end

  defp tokens(client_id),
    do: Repo.all(from t in TokenResource, where: t.client_id == ^client_id)

  defp issued(ctx) do
    {:ok, %{access_token: token}} = issue(ctx)
    token
  end

  defp expire(token, seconds_ago) do
    query = from t in TokenResource, where: t.value == ^token
    at = System.system_time(:second) - seconds_ago
    {1, _} = Repo.update_all(query, set: [expires_at: at])
    token
  end

  test "a token acts as the service account at its resource", ctx do
    assert {:ok, %{expires_in: 900, scope: "api:read"} = issued} = issue(ctx)

    assert {:ok, %{kind: :service_oauth, scopes: ["api:read"], scope: scope}} =
             GoodBase.Credentials.authenticate_bearer(issued.access_token,
               channel: :api,
               resource: Oauth.api_url()
             )

    assert scope.service_account.id == ctx.service.id
    assert scope.user == nil
    assert Repo.reload!(ctx.credential).last_used_at
  end

  test "issuing deletes the client's old expired tokens and nothing else", ctx do
    {other, secret} = service_account_oauth_client_fixture(ctx.service)
    other_old = %{ctx | credential: other, secret: secret} |> issued() |> expire(3600)

    [old, older, recent, live] = for _ <- 1..4, do: issued(ctx)
    expire(old, 90)
    expire(older, 86_400)
    expire(recent, 30)
    new = issued(ctx)

    left = ctx.credential.oauth_client_id |> tokens() |> Enum.map(& &1.value)
    assert Enum.sort(left) == Enum.sort([recent, live, new])
    assert [%{value: ^other_old}] = tokens(other.oauth_client_id)
  end

  test "no token is issued for the MCP endpoint while MCP is off", ctx do
    mcp = Oauth.account_mcp_url(ctx.account.slug)
    assert {:ok, _} = issue(ctx, "mcp:read", mcp)

    {:ok, _} = Authorization.set_account_permissions(ctx.account, :custom, ["files:view"])
    assert {:error, :invalid_target} = issue(ctx, "mcp:read", mcp)
    assert {:ok, _} = issue(ctx)

    {:ok, _} = Authorization.set_account_permissions(ctx.account, :all, [])
    assert {:ok, _} = issue(ctx, "mcp:read", mcp)

    config = Application.get_env(:goodbase, GoodBase.MCP, [])
    TestEnv.put_env_on_exit(:goodbase, GoodBase.MCP, Keyword.put(config, :enabled, false))
    assert {:error, :invalid_target} = issue(ctx, "mcp:read", mcp)
    assert {:ok, _} = issue(ctx)
  end

  test "a rollback after the token is made leaves none behind", ctx do
    assert {:error, :undo} =
             Repo.transact(fn ->
               {:ok, %{access_token: token}} = issue(ctx)
               send(self(), {:token, token})
               {:error, :undo}
             end)

    assert_received {:token, token}
    refute Boruta.AccessTokensAdapter.get_by(value: token)
  end

  test "the credential's expiry caps the token", ctx do
    for {left, range} <- [{60, 1..60}, {3600, 900..900}] do
      expires_at = DateTime.add(DateTime.utc_now(), left)

      {credential, secret} =
        service_account_oauth_client_fixture(ctx.service, expires_at: expires_at)

      assert {:ok, %{expires_in: ttl}} =
               issue(%{ctx | credential: credential, secret: secret})

      assert ttl in range
    end

    almost = DateTime.add(DateTime.utc_now(), 900, :millisecond)
    {credential, secret} = service_account_oauth_client_fixture(ctx.service, expires_at: almost)

    assert {:error, :invalid_client} = issue(%{ctx | credential: credential, secret: secret})
    assert tokens(credential.oauth_client_id) == []
  end

  test "product scopes count by their targets, not their names", ctx do
    config = Application.fetch_env!(:goodbase, Oauth)

    scopes = [
      %{name: "reports", label: "Reports", targets: [:api, :service_credential]},
      %{name: "api:secret", label: "People only", targets: [:api]}
    ]

    TestEnv.put_env_on_exit(:goodbase, Oauth, Keyword.put(config, :scopes, scopes))
    held = ["reports", "api:read"]
    {credential, secret} = service_account_oauth_client_fixture(ctx.service, scopes: held)
    ctx = %{ctx | credential: credential, secret: secret}

    assert {:ok, %{scope: "reports api:read"}} = issue(ctx, "reports api:read")
    assert {:error, :invalid_scope} = issue(ctx, "api:secret")

    assert {:error, :invalid_scope} =
             issue(ctx, "reports", Oauth.account_mcp_url(ctx.account.slug))
  end

  test "client_id/1 leaves every client that is not a service account's alone", ctx do
    id = ctx.credential.oauth_client_id
    unknown = Ecto.UUID.generate()
    assert {:ok, ^id} = ServiceTokens.client_id(String.upcase(id))
    assert {:ok, ^unknown} = ServiceTokens.client_id(unknown)

    for metadata <- [%{}, %{"identity_basis" => "dcr"}, %{"role" => "machine"}] do
      assert :error = ServiceTokens.client_id(oauth_client_fixture(metadata: metadata).id)
    end

    for other <- [nil, "", "https://client.example/doc", "a\0"] do
      assert :error = ServiceTokens.client_id(other)
    end
  end

  describe "stopping while a token is being issued" do
    # Each stop runs on its own connection while the issuer holds its locks, so
    # the rows have to be committed.
    for stop <- [:revoke_credential, :suspend_service, :suspend_account] do
      test "#{stop} leaves no live token" do
        Sandbox.unboxed_run(Repo, fn ->
          %{account: account, user: user} = member_with_template_role("owner")
          service = service_account_fixture(account)
          {credential, secret} = service_account_oauth_client_fixture(service)
          ctx = %{credential: credential, secret: secret}
          owner = account_scope_fixture(user, account)
          parent = self()

          # A client used a moment ago is not touched again. Recording its use
          # would lock the credential and hide a missing lock.
          Repo.update!(Ecto.Changeset.change(credential, last_used_at: DateTime.utc_now()))

          try do
            {stopper, {:ok, _}} =
              Repo.transaction(fn ->
                issued = issue(ctx)

                stopper =
                  Task.async(fn ->
                    Sandbox.unboxed_run(Repo, fn ->
                      send(parent, {:backend, backend()})
                      stop(unquote(stop), owner, service, credential)
                    end)
                  end)

                assert_receive {:backend, pid}, 5_000
                await_lock(pid)
                {stopper, issued}
              end)
              |> elem(1)

            assert {:ok, _} = Task.await(stopper, 15_000)
            assert [%{revoked_at: %DateTime{}}] = tokens(credential.oauth_client_id)
            assert {:error, :invalid_client} = issue(ctx)
            assert [_] = tokens(credential.oauth_client_id)
          after
            {:ok, _} = Credentials.cleanup_account_oauth_clients(account.id)
            Repo.delete!(account)
            Repo.delete!(user)
          end
        end)
      end
    end

    # Every stop locks the account too, so this one changes the credential alone.
    test "waits for a change of the credential itself" do
      Sandbox.unboxed_run(Repo, fn ->
        account = account_fixture()
        service = service_account_fixture(account)
        {credential, secret} = service_account_oauth_client_fixture(service)
        ctx = %{credential: credential, secret: secret}
        parent = self()

        try do
          {:ok, issuer} =
            Repo.transaction(fn ->
              revoked = [status: :revoked, revoked_at: DateTime.utc_now()]
              Repo.update!(Ecto.Changeset.change(credential, revoked))

              issuer =
                Task.async(fn ->
                  Sandbox.unboxed_run(Repo, fn ->
                    send(parent, {:backend, backend()})
                    issue(ctx)
                  end)
                end)

              assert_receive {:backend, pid}, 5_000
              await_lock(pid)
              issuer
            end)

          assert {:error, :invalid_client} = Task.await(issuer, 15_000)
          assert tokens(credential.oauth_client_id) == []
        after
          {:ok, _} = Credentials.cleanup_account_oauth_clients(account.id)
          Repo.delete!(account)
        end
      end)
    end

    test "a request that waited for the stop gets nothing" do
      Sandbox.unboxed_run(Repo, fn ->
        %{account: account, user: user} = member_with_template_role("owner")
        service = service_account_fixture(account)
        {credential, secret} = service_account_oauth_client_fixture(service)
        ctx = %{credential: credential, secret: secret}
        parent = self()

        try do
          {:ok, issuer} =
            Repo.transaction(fn ->
              {:ok, _} = Accounts.set_account_status(account, :suspended)

              issuer =
                Task.async(fn ->
                  Sandbox.unboxed_run(Repo, fn ->
                    send(parent, {:backend, backend()})
                    issue(ctx)
                  end)
                end)

              assert_receive {:backend, pid}, 5_000
              await_lock(pid)
              issuer
            end)

          assert {:error, :invalid_client} = Task.await(issuer, 15_000)
          assert tokens(credential.oauth_client_id) == []
        after
          {:ok, _} = Credentials.cleanup_account_oauth_clients(account.id)
          Repo.delete!(account)
          Repo.delete!(user)
        end
      end)
    end
  end

  defp stop(:revoke_credential, owner, service, credential),
    do: Credentials.revoke_credential(owner, service.id, credential.id)

  defp stop(:suspend_service, owner, service, _credential),
    do:
      ServiceAccounts.suspend(owner, service.id,
        lock_version: service.lock_version,
        reason: "stop"
      )

  defp stop(:suspend_account, owner, _service, _credential),
    do: Accounts.set_account_status(owner.account, :suspended)

  defp backend, do: Repo.query!("SELECT pg_backend_pid()").rows |> hd() |> hd()

  defp await_lock(pid, tries \\ 500)
  defp await_lock(_pid, 0), do: flunk("the other connection never waited for a lock")

  defp await_lock(pid, tries) do
    case Repo.query!("SELECT cardinality(pg_blocking_pids($1))", [pid]).rows do
      [[0]] ->
        receive do
        after
          10 -> await_lock(pid, tries - 1)
        end

      _ ->
        :ok
    end
  end
end
