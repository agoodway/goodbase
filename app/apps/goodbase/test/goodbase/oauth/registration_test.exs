defmodule GoodBase.Oauth.RegistrationTest do
  use GoodBase.DataCase, async: false

  @moduletag :mcp
  @moduletag :oauth

  import GoodBase.AccountsFixtures, only: [user_scope_fixture: 0]
  import GoodBase.OauthHelpers

  alias GoodBase.MCP.Policy
  alias GoodBase.Oauth
  alias GoodBase.Oauth.RateLimit
  alias GoodBase.Oauth.Registration
  alias GoodBase.Settings
  alias GoodBase.Settings.Cache, as: SettingsCache

  test "Oauth.scopes/0 is API scopes plus MCP policy scopes, whatever the config says" do
    put_oauth_env(scopes: ["mcp:read", "mcp:admin"])
    assert Oauth.mcp_scopes() == Policy.scopes()
    assert Oauth.scopes() == Oauth.api_scopes() ++ Policy.scopes()
    refute "mcp:admin" in Oauth.scopes()
  end

  test "the DCR allowlist is the upstream list plus extra_dcr_redirects" do
    put_oauth_env(extra_dcr_redirects: ["https://my.example/cb"])
    assert "https://my.example/cb" in Registration.redirect_allowlist()
    assert "https://claude.ai/api/mcp/auth_callback" in Registration.redirect_allowlist()
  end

  test "an extra redirect is accepted for registration, an unlisted one is not" do
    put_oauth_env(extra_dcr_redirects: ["https://my.example/cb"])

    assert {:ok, _client} =
             GoodBase.Oauth.register_dynamic_client(%{
               "redirect_uris" => ["https://my.example/cb"]
             })

    assert {:error, :invalid_redirect_uri, _} =
             GoodBase.Oauth.register_dynamic_client(%{
               "redirect_uris" => ["https://other.example/cb"]
             })
  end

  test "the default allowlist has the current cloud-agent callbacks" do
    allowlist = Registration.redirect_allowlist()

    for uri <- [
          "https://cursor.com/agents/mcp/oauth/callback",
          "https://cursor.com/bot/mcp/oauth/callback",
          "https://claude.com/api/mcp/auth_callback",
          "https://console.x.ai/connectors-oauth-exchange-code/"
        ] do
      assert uri in allowlist
      assert {:ok, _} = Oauth.register_dynamic_client(%{"redirect_uris" => [uri]})
    end
  end

  test "OAUTH_EXTRA_DCR_REDIRECTS entries are accepted for registration" do
    put_oauth_env(runtime_dcr_redirects: ["https://ops.example/cb"])

    assert "https://claude.ai/api/mcp/auth_callback" in Registration.redirect_allowlist()

    assert {:ok, _} =
             Oauth.register_dynamic_client(%{"redirect_uris" => ["https://ops.example/cb"]})
  end

  describe "open https registration" do
    test "is off by default: an unlisted https redirect is refused" do
      refute Registration.allow_any_https?()

      assert {:error, :invalid_redirect_uri, _} =
               Oauth.register_dynamic_client(%{"redirect_uris" => ["https://new.example/cb"]})
    end

    test "a superadmin turns it on at /admin/settings without a deploy" do
      on_exit(fn -> SettingsCache.delete("oauth:dcr_allow_any_https") end)

      assert :ok = Settings.put("oauth:dcr_allow_any_https", "true", user_scope_fixture())

      assert {:ok, _} =
               Oauth.register_dynamic_client(%{"redirect_uris" => ["https://new.example/cb"]})
    end

    test "when on, accepts any https redirect and still refuses unsafe ones" do
      put_oauth_env(dcr_allow_any_https: true)
      assert Registration.allow_any_https?()

      assert {:ok, _} =
               Oauth.register_dynamic_client(%{"redirect_uris" => ["https://new.example/cb"]})

      for uri <- [
            "http://new.example/cb",
            "https://new.example/cb#frag",
            "https://user@new.example/cb",
            "https://new.example/c b",
            "javascript://new.example/%0Aalert(1)",
            "myapp://callback"
          ] do
        assert {:error, :invalid_redirect_uri, _} =
                 Oauth.register_dynamic_client(%{"redirect_uris" => [uri]}),
               "accepted #{uri}"
      end
    end
  end

  describe "the initial access token" do
    defp register_with(authorization) do
      conn = %{
        Plug.Test.conn(:post, "/oauth/register")
        | req_headers:
            [{"content-type", "application/json"}] ++
              Enum.map(authorization, &{"authorization", &1})
      }

      Oauth.register_dynamic_client(%{"redirect_uris" => ["http://127.0.0.1/cb"]},
        conn: conn,
        client_ip: "203.0.113.5"
      )
    end

    setup do: put_oauth_env(dcr_initial_access_token: "iat-secret")

    test "is accepted under any case of the bearer scheme, with spaces around it" do
      for header <- ["Bearer iat-secret", "bEaReR iat-secret", "Bearer   iat-secret "] do
        assert {:ok, _client} = register_with([header]), "refused #{inspect(header)}"
      end
    end

    test "matches a configured token that has spaces around it" do
      put_oauth_env(dcr_initial_access_token: " iat-secret\n")

      assert {:ok, _client} = register_with(["Bearer iat-secret"])
    end

    test "a configured token of only spaces refuses every request" do
      put_oauth_env(dcr_initial_access_token: "   ")

      for headers <- [[], ["Bearer "], ["Bearer    "]] do
        assert {:error, :invalid_client, _message} = register_with(headers)
      end
    end

    test "is refused when wrong, blank, repeated or under another scheme" do
      for headers <- [
            [],
            ["bEaReR wrong"],
            ["Bearer"],
            ["Bearer "],
            ["Bearer    "],
            ["Bearer iat-secret", "Bearer iat-secret"],
            ["Basic iat-secret"]
          ] do
        assert {:error, :invalid_client, "initial access token is required"} =
                 register_with(headers),
               "accepted #{inspect(headers)}"
      end
    end
  end

  test "registration emits a dcr telemetry event" do
    ref = make_ref()
    id = "dcr-test-#{inspect(ref)}"
    parent = self()

    :telemetry.attach(
      id,
      [:goodbase, :oauth, :dcr],
      fn _event, measurements, metadata, _ -> send(parent, {ref, measurements, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    assert {:ok, _} =
             GoodBase.Oauth.register_dynamic_client(%{
               "redirect_uris" => ["http://127.0.0.1/cb"]
             })

    assert_receive {^ref, %{count: 1}, %{result: :ok, reason: nil}}
  end

  test "a rejected registration emits a client_error dcr event with the reason" do
    ref = make_ref()
    id = "dcr-test-#{inspect(ref)}"
    parent = self()

    :telemetry.attach(
      id,
      [:goodbase, :oauth, :dcr],
      fn _event, _measurements, metadata, _ -> send(parent, {ref, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    assert {:error, _, _} =
             GoodBase.Oauth.register_dynamic_client(%{
               "redirect_uris" => ["https://other.example/cb"]
             })

    assert_receive {^ref, %{result: :client_error, reason: :invalid_redirect_uri}}
  end

  test "the rate limit is keyed by the IP string passed in" do
    put_oauth_env(dcr_ip_limit: 1, dcr_global_limit: 1_000)
    ip = "203.0.113.#{System.unique_integer([:positive]) |> rem(250)}"
    assert :ok = RateLimit.hit_dcr(ip)
    assert {:error, :rate_limited} = RateLimit.hit_dcr(ip)
    assert :ok = RateLimit.hit_dcr("198.51.100.7")
  end

  test "a hit deletes the windows before the current one" do
    old_window = DateTime.add(DateTime.utc_now(:second), -2 * 3_600, :second)

    Repo.query!(
      """
      INSERT INTO oauth_rate_limits (id, bucket, window_started_at, count, inserted_at, updated_at)
      VALUES ($1, 'dcr:ip:stale', $2, 3, NOW(), NOW())
      """,
      [Ecto.UUID.bingenerate(), old_window]
    )

    assert :ok = RateLimit.hit_dcr("203.0.113.77")

    assert %{rows: [[0]]} =
             Repo.query!("SELECT count(*) FROM oauth_rate_limits WHERE bucket = 'dcr:ip:stale'")

    assert %{rows: [[n]]} = Repo.query!("SELECT count(*) FROM oauth_rate_limits")
    assert n == 2
  end

  test "the pepper comes from the Oauth config only" do
    put_oauth_env(rate_limit_pepper: nil)
    assert_raise ArgumentError, ~r/rate_limit_pepper/, fn -> RateLimit.hit_dcr("203.0.113.9") end
  end
end
