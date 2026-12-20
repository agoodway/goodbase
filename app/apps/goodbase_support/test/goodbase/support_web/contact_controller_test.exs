defmodule GoodBase.SupportWeb.ContactControllerTest do
  use GoodBase.SupportWeb.ConnCase, async: false

  alias GoodBase.Repo
  alias GoodBase.Support.{Contact, PubSub, Session, Ticket}
  alias GoodBase.TestEnv

  @origin "https://relay.example"
  @body %{"name" => " Morgan ", "email" => " morgan@example.org ", "message" => " Hello "}

  setup do
    plugs = Application.get_env(:goodbase_web, :pre_parser_plugs, [])

    TestEnv.put_env_on_exit(
      :goodbase_web,
      :pre_parser_plugs,
      Keyword.put(plugs, :contact, {GoodBase.SupportWeb.ContactController, [origins: [@origin]]})
    )

    %{key: Ecto.UUID.generate()}
  end

  test "creates one anonymous ticket and accepts concurrent retries", %{key: key} do
    :ok = PubSub.subscribe(PubSub.admin_tickets_topic())
    results = Task.async_stream(1..2, fn _ -> submit(key) |> json_response(201) end)
    assert Enum.to_list(results) == List.duplicate({:ok, %{"ok" => true}}, 2)

    assert [
             %Ticket{
               account_id: nil,
               requester_user_id: nil,
               requester_name: "Morgan",
               requester_email: "morgan@example.org",
               description: "Hello"
             }
           ] = Repo.all(Ticket)

    assert Repo.aggregate(Session, :count) == 1
    assert_received {:ticket_updated, _}
    refute_received {:ticket_updated, _}
    assert json_response(submit(key, %{@body | "message" => "Changed"}), 409) == %{"ok" => false}
  end

  test "rolling back a contact does not notify the inbox", %{key: key} do
    :ok = PubSub.subscribe(PubSub.admin_sessions_topic())
    :ok = PubSub.subscribe(PubSub.admin_tickets_topic())

    assert {:error, :cancelled} =
             Repo.transact(fn ->
               assert :ok = Contact.submit(Ecto.UUID.dump!(key), @body, "127.0.0.1")

               {:error, :cancelled}
             end)

    refute_received {:session_updated, _}
    refute_received {:ticket_updated, _}
    assert Repo.aggregate(Session, :count) == 0
    assert Repo.aggregate(Ticket, :count) == 0
  end

  test "rejects malformed, oversized and untrusted requests without writes", %{key: key} do
    for body <- [
          "{",
          [],
          %{@body | "name" => nil},
          %{@body | "name" => String.duplicate("a", 121)},
          %{@body | "email" => "wrong"},
          %{@body | "message" => " "},
          %{@body | "message" => String.duplicate("x", 20_001)},
          Map.put(@body, "extra", String.duplicate("x", 131_073))
        ] do
      assert json_response(submit(key, body), 422) == %{"ok" => false}
    end

    assert json_response(submit("invalid"), 422) == %{"ok" => false}
    assert json_response(submit(key, @body, "https://other.example"), 403) == %{"ok" => false}
    assert Repo.aggregate(Session, :count) == 0
  end

  test "a rate-limited transaction rolls back its claim", %{key: key} do
    TestEnv.put_env_on_exit(:goodbase, GoodBase.RateLimit, enabled: true, buckets: [])
    GoodBase.RateLimit.reset()
    on_exit(&GoodBase.RateLimit.reset/0)
    TestEnv.put_env_on_exit(:goodbase_support, :rate_limits, anonymous_session: [ip_limit: 1])
    assert json_response(submit(Ecto.UUID.generate()), 201)["ok"]
    assert json_response(submit(key), 429) == %{"ok" => false}
    assert Repo.aggregate(Session, :count) == 1
    # The refused attempt counts too: the limiter is outside the transaction.
    Application.put_env(:goodbase_support, :rate_limits, anonymous_session: [ip_limit: 3])
    assert json_response(submit(key), 201)["ok"]
    assert Repo.aggregate(Ticket, :count) == 2
  end

  test "fails closed without configured delivery origins", %{key: key} do
    Application.put_env(:goodbase_web, :pre_parser_plugs,
      contact: {GoodBase.SupportWeb.ContactController, []}
    )

    assert json_response(submit(key), 503) == %{"ok" => false}
    assert Repo.aggregate(Session, :count) == 0
  end

  defp submit(key, body \\ @body, origin \\ @origin) do
    build_conn()
    |> put_req_header("origin", origin)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("idempotency-key", key)
    |> post("/support/contact", if(is_binary(body), do: body, else: Jason.encode!(body)))
  end
end
