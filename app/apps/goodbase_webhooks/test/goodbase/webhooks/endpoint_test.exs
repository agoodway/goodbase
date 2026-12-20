defmodule GoodBase.Webhooks.EndpointTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.WebhooksFixtures

  alias GoodBase.Webhooks.Endpoint

  test "the secret round-trips and is stored encrypted" do
    endpoint = endpoint_fixture(account_fixture())
    "whsec_" <> _ = secret = endpoint.secret

    assert Repo.get!(Endpoint, endpoint.id).secret == secret

    %{rows: [[raw]]} =
      Repo.query!("SELECT secret FROM webhook_endpoints WHERE id = $1", [
        Ecto.UUID.dump!(endpoint.id)
      ])

    refute raw =~ secret
    refute raw =~ String.replace_prefix(secret, "whsec_", "")
  end

  test "inspect hides the secrets" do
    endpoint = endpoint_fixture(account_fixture())
    refute inspect(endpoint) =~ endpoint.secret
  end

  test "new_secret/0 is whsec_ and 32 random bytes" do
    "whsec_" <> encoded = Endpoint.new_secret()
    assert byte_size(Base.decode64!(encoded)) == 32
    refute Endpoint.new_secret() == Endpoint.new_secret()
  end

  describe "changeset/2" do
    test "accepts a public https URL and known types or whole sources" do
      changeset =
        Endpoint.changeset(%Endpoint{}, %{
          url: " https://93.184.215.14/hook ",
          event_types: ["example:ping", "example:*", "example:ping"]
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_change(changeset, :url) == "https://93.184.215.14/hook"
      assert Ecto.Changeset.get_change(changeset, :event_types) == ["example:ping", "example:*"]
    end

    test "requires a URL and at least one event type" do
      changeset = Endpoint.changeset(%Endpoint{}, %{event_types: []})
      assert %{url: [_], event_types: [_]} = errors_on(changeset)
    end

    test "rejects unknown event types and unknown sources" do
      changeset =
        Endpoint.changeset(%Endpoint{}, %{
          url: "https://93.184.215.14",
          event_types: ["example:nope", "unknown_source:*", "example:ping"]
        })

      assert %{event_types: [message]} = errors_on(changeset)
      assert message =~ "example:nope"
      assert message =~ "unknown_source:*"
      refute message =~ "example:ping"
    end

    test "rejects a private URL" do
      changeset =
        Endpoint.changeset(%Endpoint{}, %{url: "https://10.0.0.5", event_types: ["example:*"]})

      assert %{url: ["must be a public address, not a private or local one"]} =
               errors_on(changeset)
    end
  end

  test "one delivery per event and endpoint" do
    account = account_fixture()
    endpoint = endpoint_fixture(account)

    event =
      Repo.insert!(%GoodBase.Webhooks.Event{
        id: Ecto.UUID.generate(),
        account_id: account.id,
        type: "example:ping",
        body: "{}",
        occurred_at: DateTime.utc_now()
      })

    delivery = fn ->
      %GoodBase.Webhooks.Delivery{
        event_id: event.id,
        endpoint_id: endpoint.id,
        account_id: account.id
      }
    end

    Repo.insert!(delivery.())

    assert_raise Ecto.ConstraintError, fn -> Repo.insert!(delivery.()) end
  end
end
