defmodule GoodBase.Webhooks.Inbound.EndpointTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound.{Endpoint, Event}
  alias GoodBase.Webhooks.Release

  defmodule ConfigurableHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "configurable_schema_test",
      name: "Configurable",
      verifier: :configurable

    @impl true
    def handle_event(_event), do: :ok
  end

  setup do
    prev = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [GoodBase.Webhooks.Inbound.Example, ConfigurableHandler]
    )

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end
    end)

    :ok
  end

  defp insert_endpoint(attrs) do
    secret = Map.get(attrs, :secret, Endpoint.new_secret(:standard_webhooks))
    token = Map.get(attrs, :token, Endpoint.new_token())

    %Endpoint{token: token, secret: secret}
    |> Endpoint.create_changeset(
      Map.merge(%{name: "Example", handler: "example"}, Map.drop(attrs, [:secret, :token]))
    )
    |> Repo.insert!()
  end

  test "encrypts secrets at rest, redacts on inspect, and re-encrypts via Release" do
    secret = Endpoint.new_secret(:standard_webhooks)
    endpoint = insert_endpoint(%{secret: secret})

    reloaded = Repo.get!(Endpoint, endpoint.id)
    assert reloaded.secret == secret
    refute inspect(reloaded) =~ secret

    %{rows: [[raw_bytes]]} =
      Repo.query!(
        "SELECT secret FROM inbound_webhook_endpoints WHERE id = $1",
        [Ecto.UUID.dump!(endpoint.id)]
      )

    refute String.contains?(raw_bytes, secret)
    assert Release.reencrypt_all() >= 1
    assert Repo.get!(Endpoint, endpoint.id).secret == secret
  end

  test "generates whin_ tokens and enforces uniqueness" do
    token = Endpoint.new_token()
    assert String.starts_with?(token, "whin_")

    _first = insert_endpoint(%{token: token})

    assert {:error, changeset} =
             %Endpoint{token: token, secret: Endpoint.new_secret(:standard_webhooks)}
             |> Endpoint.create_changeset(%{name: "Dup", handler: "example"})
             |> Repo.insert()

    assert errors_on(changeset)[:token]
  end

  test "create_changeset derives auth_type from pinned handler and validates configurable handlers" do
    pinned =
      Endpoint.create_changeset(%Endpoint{}, %{
        name: "Example",
        handler: "example",
        auth_type: :bearer
      })

    assert pinned.valid?
    assert Ecto.Changeset.get_field(pinned, :auth_type) == :standard_webhooks

    unknown = Endpoint.create_changeset(%Endpoint{}, %{name: "Bad", handler: "nope"})
    refute unknown.valid?
    assert errors_on(unknown)[:handler]

    bad_hmac =
      Endpoint.create_changeset(%Endpoint{}, %{
        name: "Bad HMAC",
        handler: "configurable_schema_test",
        auth_type: :hmac_sha256,
        auth_config: %{}
      })

    refute bad_hmac.valid?
    assert errors_on(bad_hmac)[:auth_config]

    bad_custom =
      Endpoint.create_changeset(%Endpoint{}, %{
        name: "No Custom",
        handler: "configurable_schema_test",
        auth_type: :custom
      })

    refute bad_custom.valid?
    assert errors_on(bad_custom)[:auth_type]

    good_hmac =
      Endpoint.create_changeset(%Endpoint{}, %{
        name: "Good HMAC",
        handler: "configurable_schema_test",
        auth_type: :hmac_sha256,
        auth_config: %{"header" => "X-Hub-Signature-256", "prefix" => "sha256="}
      })

    assert good_hmac.valid?
    assert Ecto.Changeset.get_field(good_hmac, :auth_config)["header"] == "x-hub-signature-256"
  end

  test "validate_secret checks whsec_ base64 for standard_webhooks and non-empty for others" do
    assert :ok ==
             Endpoint.validate_secret(:standard_webhooks, Endpoint.new_secret(:standard_webhooks))

    assert {:error, _} = Endpoint.validate_secret(:standard_webhooks, "not_whsec")
    assert {:error, _} = Endpoint.validate_secret(:standard_webhooks, "whsec_***")
    assert :ok == Endpoint.validate_secret(:bearer, "my-secret-token")
    assert {:error, _} = Endpoint.validate_secret(:bearer, "   ")
  end

  test "active_secrets includes previous_secret only before expiry" do
    now = DateTime.utc_now()
    future = DateTime.add(now, 3600, :second)
    past = DateTime.add(now, -60, :second)

    ep = %Endpoint{secret: "s2", previous_secret: "s1", previous_secret_expires_at: future}
    assert Endpoint.active_secrets(ep, now) == ["s2", "s1"]

    expired = %{ep | previous_secret_expires_at: past}
    assert Endpoint.active_secrets(expired, now) == ["s2"]
  end

  test "partial unique index enforces (endpoint_id, external_id) when external_id is non-nil" do
    ep1 = insert_endpoint(%{name: "One"})
    ep2 = insert_endpoint(%{name: "Two"})
    now = DateTime.utc_now()

    base = %Event{
      endpoint_id: ep1.id,
      handler: "example",
      raw_body: "{}",
      received_at: now
    }

    Repo.insert!(%{base | external_id: "msg_1"})

    assert_raise Ecto.ConstraintError, fn ->
      Repo.insert!(%{base | external_id: "msg_1"})
    end

    # Same external_id on another endpoint is allowed.
    Repo.insert!(%{base | endpoint_id: ep2.id, external_id: "msg_1"})

    # Multiple nil external_ids on the same endpoint are allowed.
    Repo.insert!(%{base | external_id: nil})
    Repo.insert!(%{base | external_id: nil})
  end
end
