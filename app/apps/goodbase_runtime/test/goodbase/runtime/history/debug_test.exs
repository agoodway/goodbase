defmodule GoodBase.Runtime.History.DebugTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.DebugLog.Entry
  alias GoodBase.Repo
  alias GoodBase.Runtime
  alias GoodBase.Runtime.{Development, Dispatch, Generation, History, Identity}
  alias GoodBase.Runtime.History.{Capture, Debug, Store}

  @at ~U[2026-12-14 00:00:00.123456Z]
  @event "account.created"

  setup do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    start_supervised!({Store, []})
    :ok
  end

  defp seed(n, account, correlation) do
    private = %{"headers" => %{"authorization" => String.duplicate("SECRET", 10_000)}}

    rows =
      for _ <- 1..n do
        %{
          id: Ecto.UUID.generate(),
          event: @event,
          level: "error",
          occurred_at: @at,
          inserted_at: @at,
          account_id: account,
          correlation_id: correlation,
          data: private
        }
      end

    Repo.insert_all(Entry, rows, log: false)
    Enum.sort(Enum.map(rows, &("d_" <> &1.id)))
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 900

  test "inclusive filters and tuple seeks keep equal timestamps stable without a writer" do
    account = Ecto.UUID.generate()
    [first, middle, last] = seed(3, account, "req_7")
    seed(1, Ecto.UUID.generate(), "req_7")

    assert {:ok, %{"sources" => [%{"writer_enabled" => false, "available" => true}]}} =
             Debug.status()

    p = %{
      "source" => "debug",
      "account_id" => account,
      "level" => "error",
      "event" => @event,
      "since" => DateTime.to_iso8601(@at),
      "until" => DateTime.to_iso8601(@at),
      "correlation_id" => "req_7",
      "limit" => 2
    }

    assert {:ok, %{"records" => [%{"id" => ^last}, %{"id" => ^middle}], "next_cursor" => token}} =
             Debug.page(p, deadline())

    resume = Map.put(p, "cursor", token)

    assert {:ok, %{"records" => [%{"id" => ^first}], "next_cursor" => nil}} =
             Debug.page(resume, deadline())

    assert {:error, :invalid_cursor} = Debug.page(%{resume | "level" => "warning"}, deadline())
    assert {:error, _} = Debug.page(%{resume | "cursor" => token <> "x"}, deadline())

    for {key, value} <- [
          {"level", "warning"},
          {"event", "account.deleted"},
          {"correlation_id", "req_8"}
        ] do
      assert {:ok, %{"records" => []}} = Debug.page(Map.put(p, key, value), deadline())
    end

    assert {:ok, %{"record" => record}} = Debug.get(middle, deadline())
    assert record["message"] == nil and record["fields"] == %{}
    refute Jason.encode!(record) =~ "SECRET"
    refute Jason.encode!(record) =~ account
    assert {:error, :not_found} = Debug.get("d_" <> Ecto.UUID.generate(), deadline())
    assert {:error, :not_found} = Debug.context("d_" <> Ecto.UUID.generate(), 1, 1, deadline())
  end

  test "context seeks both sides in order, without reflecting malformed correlation text" do
    [first, second, anchor, last] = seed(4, Ecto.UUID.generate(), "Bearer_SECRET")
    assert {:ok, data} = Debug.context(anchor, 3, 2, deadline())
    assert Enum.map(data["before"], & &1["id"]) == [first, second]
    assert Enum.map(data["after"], & &1["id"]) == [last]
    assert data["anchor"]["correlation_id"] == nil
    assert Enum.sort(data["coverage"]["gaps"]) == ~w(after_missing before_missing)
    refute Jason.encode!(data) =~ "SECRET"
  end

  test "a hundred large private payloads stay outside the bounded dispatcher" do
    account = Ecto.UUID.generate()
    seed(100, account, "req_8")
    [{Generation, slots}] = Development.children()
    {Dispatch, opts} = List.keyfind(slots[:workers], Dispatch, 0)
    start_supervised!({Identity, app_dir: Path.expand("../../../../../..", __DIR__)})

    start_supervised!(
      {Dispatch,
       Keyword.merge(opts,
         features: [{"history.v1", History}],
         grants: MapSet.new(["inspection.v1", "history.v1"]),
         component_count: fn -> 6 end
       )}
    )

    assert {:ok, _} = Runtime.request("history.status", %{})

    assert {:ok, reply} =
             Runtime.request("history.page", %{
               "source" => "debug",
               "account_id" => account,
               "limit" => 100
             })

    assert length(reply["data"]["records"]) == 100
    refute Jason.encode!(reply) =~ "SECRET"
    id = hd(reply["data"]["records"])["id"]
    assert {:ok, _} = Runtime.request("history.get", %{"source" => "debug", "id" => id})

    assert {:ok, _} =
             Runtime.request("history.context", %{
               "source" => "debug",
               "anchor" => id,
               "before" => 10,
               "after" => 10
             })
  end

  test "unavailable pool has sanitized failures and does not hide other sources" do
    original = Repo.put_dynamic_repo(:missing_history_repo)

    try do
      assert {:error, :unavailable} = Debug.page(%{"source" => "debug"}, deadline())

      ctx = %{
        principal: :in_vm,
        profile: :dev_local,
        grants: MapSet.new(["history.v1"]),
        deadline_ms: deadline()
      }

      assert {:ok, %{"sources" => [logger, debug, telemetry]}, [%{"code" => "unavailable"}]} =
               History.handle(ctx, "history.status", %{})

      assert logger["available"] and telemetry["available"]
      refute debug["available"]
    after
      Repo.put_dynamic_repo(original)
    end
  end

  test "history reads emit no Repo queries while ordinary traffic remains visible" do
    [id] = seed(1, Ecto.UUID.generate(), "req_7")
    observer = self()

    start_supervised!(
      {Capture, sink: fn row -> if self() == observer, do: send(observer, {:captured, row}) end}
    )

    handler = make_ref()
    :ok = :telemetry.attach(handler, [:goodbase, :repo, :query], &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = Debug.status()
        assert {:ok, _} = Debug.page(%{"source" => "debug"}, deadline())
        assert {:ok, _} = Debug.get(id, deadline())
        assert {:ok, _} = Debug.context(id, 1, 1, deadline())
        assert {:error, :timeout} = Debug.get(id, System.monotonic_time(:millisecond))
      end)

    refute log =~ "debug_log_entries"
    refute_received {:captured, _}
    refute_received :query
    Repo.query!("SELECT 1")
    assert_received :query
    assert_received {:captured, %{"event" => "goodbase.repo.query"}}
  end

  def observe(_, _, _, pid), do: send(pid, :query)
end
