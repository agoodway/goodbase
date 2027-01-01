defmodule GoodBase.RuntimeWeb.UnitExamplesTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.{Instrumentation, TestEnv}
  alias GoodBase.Runtime.Production
  alias GoodBase.Runtime.Production.{Operator, Reads, Release}

  @unit "/admin/units/members.add"

  # Stands in for the reads, and holds each one until the test answers it.
  defmodule Gate do
    def search(_scope, account, _operation, _filters, _window), do: wait({:search, account.id})
    def more(search), do: wait({:more, search})
    def open(_scope, account_id, id), do: wait({:open, account_id, id})

    defp wait(call) do
      ref = make_ref()
      send(Application.fetch_env!(:goodbase_runtime, __MODULE__), {__MODULE__, self(), ref, call})
      receive do: ({^ref, reply} -> reply)
    end
  end

  setup %{conn: conn} do
    account = account_fixture(%{name: "Northwind"})
    other = account_fixture(%{name: "Contoso"})
    aliases = %{{"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add"}

    policy = [
      enabled: true,
      deployment: Ecto.UUID.generate(),
      policy_version: 1,
      accounts:
        for(
          id <- [account.id, other.id],
          do: %{id: id, rules: [], aliases: aliases, capture_units: ["members.add"]}
        )
    ]

    TestEnv.put_env_on_exit(:goodbase_runtime, Production, policy)

    TestEnv.put_env_on_exit(:goodbase_runtime, Release,
      trusted_tls: true,
      release_id: "test",
      cursor_key: :crypto.strong_rand_bytes(32)
    )

    TestEnv.put_env_on_exit(:goodbase_runtime, :unit_examples_source, Gate)
    TestEnv.put_env_on_exit(:goodbase_runtime, Gate, self())

    {:ok, :applied} = Operator.provision(policy, :absent)
    start_supervised!(Release)
    eventually(fn -> Process.whereis(Reads) end)

    {:ok, view, _} = live(log_in_user(conn, superadmin_fixture()), @unit)
    %{view: view, account: account, other: other}
  end

  defp eventually(fun, n \\ 150)
  defp eventually(_, 0), do: flunk("Runtime did not start")
  defp eventually(fun, n), do: fun.() || (Process.sleep(20) && eventually(fun, n - 1))

  defp submit(view, account) do
    view |> form("#unit-examples-form", account: account.slug) |> render_submit()
    assert_receive {Gate, pid, ref, {:search, id}}
    assert id == account.id
    {pid, ref}
  end

  # The result reaches the view before its task exits, so the next render shows it.
  defp answer(view, {pid, ref}, reply) do
    monitor = Process.monitor(pid)
    send(pid, {ref, reply})
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
    render(view)
  end

  defp page(ids, next \\ nil) do
    {:ok,
     %{
       examples: Enum.map(ids, &example/1),
       gaps: [],
       next: next,
       skipped: %{},
       captures?: true,
       limits: %{}
     }}
  end

  defp example(id) do
    at = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(:second), -600))

    %{
      "incident_id" => id,
      "duration_us" => 1_000_000,
      "operation" => %{
        "completed_at" => at,
        "outcome" => "success",
        "build_id" => Instrumentation.build_id(),
        "duration_us" => 812_000
      }
    }
  end

  defp shown(view),
    do: for(id <- ~w(a1 a2 b1), has_element?(view, "#example-#{id}"), do: id)

  test "a page an earlier search asked for doesn't replace a newer search", c do
    a = submit(c.view, c.account)
    answer(c.view, a, page(["a1"], "next"))
    assert shown(c.view) == ["a1"]

    c.view |> element("#unit-examples-more") |> render_click()
    assert_receive {Gate, pid, ref, {:more, _}}
    more = {pid, ref}

    b = submit(c.view, c.other)
    answer(c.view, b, page(["b1"]))
    assert shown(c.view) == ["b1"]

    answer(c.view, more, page(["a1", "a2"]))
    assert shown(c.view) == ["b1"]
    refute has_element?(c.view, "#unit-examples-more")

    c.view |> element("#open-b1") |> render_click()
    assert_receive {Gate, _, _, {:open, account_id, "b1"}}
    assert account_id == c.other.id
  end

  test "an example opened for one account doesn't open after switching to another", c do
    a = submit(c.view, c.account)
    answer(c.view, a, page(["a1"]))

    c.view |> element("#open-a1") |> render_click()
    assert_receive {Gate, pid, ref, {:open, account_id, "a1"}}
    assert account_id == c.account.id
    assert has_element?(c.view, "#unit-example-loading")

    b = submit(c.view, c.other)
    refute has_element?(c.view, "#unit-example-loading")
    answer(c.view, b, page(["b1"]))

    answer(c.view, {pid, ref}, {:ok, detail()})
    refute has_element?(c.view, "#unit-example-detail")
    refute has_element?(c.view, "#unit-example-loading")
    assert shown(c.view) == ["b1"]
  end

  defp detail do
    at = DateTime.to_iso8601(DateTime.utc_now(:second))

    %{
      "duration_us" => 1_000_000,
      "db" => %{"observed_queries" => 0, "query_time_us" => 0},
      "action" => "save",
      "started_at" => at,
      "ended_at" => at,
      "release_id" => "test",
      "events" => []
    }
  end
end
