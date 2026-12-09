defmodule GoodBaseWeb.AuditRequestInfoTest do
  # Not async: the test turns audit logging on in the application env.
  use GoodBaseWeb.ConnCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures

  alias GoodBase.Repo

  setup do
    previous = Application.get_env(:goodbase, GoodBase.Audit)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:goodbase, GoodBase.Audit, previous),
        else: Application.delete_env(:goodbase, GoodBase.Audit)
    end)

    Application.put_env(:goodbase, GoodBase.Audit,
      api_key: "sk_test",
      base_url: "https://goodaudit.test"
    )
  end

  test "a sign-in is recorded with the client's IP and user agent", %{conn: conn} do
    user = set_password(user_fixture())

    conn
    |> put_req_header("x-forwarded-for", "198.51.100.7")
    |> put_req_header("user-agent", "TestBrowser/1.0")
    |> post(~p"/users/log-in", %{
      "user" => %{"email" => user.email, "password" => valid_user_password()}
    })

    [input] =
      Repo.all(
        from(r in "runs",
          prefix: "pgflow",
          where: r.flow_slug == "audit_deliver",
          select: r.input
        )
      )

    assert %{
             "action" => "user.logged_in",
             "actor_id" => actor_id,
             "source_ip" => "198.51.100.7",
             "user_agent" => "TestBrowser/1.0"
           } = input["entry"]

    assert actor_id == user.id
  end
end
