defmodule GoodBase.Oauth.RegistrationTest do
  use GoodBase.DataCase, async: false

  import GoodBase.OauthHelpers

  alias GoodBase.MCP.Policy
  alias GoodBase.Oauth
  alias GoodBase.Oauth.RateLimit
  alias GoodBase.Oauth.Registration

  test "Oauth.scopes/0 is the policy's list, whatever the config says" do
    put_oauth_env(scopes: ["mcp:read", "mcp:admin"])
    assert Oauth.scopes() == Policy.scopes()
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
