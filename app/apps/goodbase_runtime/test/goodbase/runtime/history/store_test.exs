defmodule GoodBase.Runtime.History.StoreTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.History.{Cursor, Fakes, Store}

  defp record, do: Map.delete(Fakes.fixture("context")["anchor"], "id")
  defp deadline, do: System.monotonic_time(:millisecond) + 750

  defp page(params \\ %{}) do
    {:ok, data} = Store.page(Map.put(params, "source", "logger"), deadline())
    data
  end

  test "equal timestamps, exact eviction, idle expiry and a new generation" do
    clock = :atomics.new(1, [])
    start_supervised!({Store, max_rows: 2, clock: fn -> :atomics.get(clock, 1) end})
    for _ <- 1..3, do: assert(:ok = Store.offer(record()))
    params = %{"limit" => 1}
    first = page(params)
    assert [%{"id" => "l_3"}] = first["records"]
    assert first["coverage"]["evicted"] == 1
    resume = Map.put(params, "cursor", first["next_cursor"])
    assert %{"records" => [%{"id" => "l_2"}], "next_cursor" => nil} = page(resume)
    :atomics.put(clock, 1, 1_800_001)
    assert %{"records" => [], "coverage" => %{"evicted" => 3}} = page(resume)
    assert {:error, :not_found} = Store.get("l_2", deadline())
    stop_supervised!(Store)
    start_supervised!(Store)
    assert {:error, :cursor_expired} = Store.page(Map.put(resume, "source", "logger"), deadline())
  end

  test "late backdated inserts never enter the pinned page and context seeks both ways" do
    start_supervised!(Store)
    for _ <- 1..3, do: Store.offer(record())
    cursor = page(%{"limit" => 2})["next_cursor"]
    Store.offer(%{record() | "at" => "2020-01-01T00:00:00Z"})
    data = page(%{"limit" => 2, "cursor" => cursor})
    assert [%{"id" => "l_1"}] = data["records"]
    assert "clock_regression" in data["coverage"]["gaps"]

    assert {:ok,
            %{"before" => [%{"id" => "l_1"}], "after" => [%{"id" => "l_3"}, %{"id" => "l_4"}]}} =
             Store.context("l_2", 1, 2, deadline())

    assert {:error, :invalid_cursor} =
             Store.page(%{"source" => "logger", "cursor" => cursor, "limit" => 1}, deadline())

    assert {:error, :invalid_cursor} = Cursor.decode(cursor <> "!", Store.key())

    assert {:error, :timeout} =
             Store.page(%{"source" => "logger"}, 0 + System.monotonic_time(:millisecond))
  end

  test "eviction while paging reports a gap and never restarts" do
    start_supervised!({Store, max_rows: 2})
    for _ <- 1..2, do: Store.offer(record())
    cursor = page(%{"limit" => 1})["next_cursor"]
    Store.offer(record())

    assert %{"records" => [], "coverage" => %{"partial" => true, "evicted" => 1}} =
             page(%{"limit" => 1, "cursor" => cursor})
  end

  test "concurrent offers are bounded, including when a producer dies after claiming a slot" do
    pid = start_supervised!({Store, pending: 3})
    :sys.suspend(pid)
    row = record()

    producer =
      spawn(fn ->
        :ok = Store.offer(row)
        exit(:kill)
      end)

    ref = Process.monitor(producer)
    assert_receive {:DOWN, ^ref, :process, ^producer, _}
    results = 1..99 |> Task.async_stream(fn _ -> Store.offer(row) end) |> Enum.to_list()
    assert Enum.all?(results, &(&1 == {:ok, :ok}))
    :sys.resume(pid)
    assert %{"coverage" => %{"dropped" => 0, "overwritten" => 98}, "records" => [_, _]} = page()
    assert :ok = Store.offer(row)
    assert {:error, :oversize} = Store.offer(%{row | "message" => String.duplicate("x", 5000)})
    assert %{"dropped" => 1, "overwritten" => 98} = page()["coverage"]
  end

  test "prolonged overload keeps the newest of each lane and charges the displaced source" do
    pid = start_supervised!({Store, pending: 24})
    row = record()

    exception = %{
      row
      | "source" => "telemetry",
        "event" => "phoenix.router_dispatch.exception",
        "level" => nil,
        "message" => nil
    }

    :sys.suspend(pid)

    try do
      for _ <- 1..100, do: :ok = Store.offer(exception)
      for level <- ~w(warning error), do: :ok = Store.offer(%{row | "level" => level})
      for i <- 1..5000, do: :ok = Store.offer(%{row | "message" => Integer.to_string(i)})
    after
      :sys.resume(pid)
    end

    data = page(%{"limit" => 100})

    assert Enum.map(data["records"], & &1["message"]) ==
             Enum.map(5000..4980//-1, &Integer.to_string/1) ++ [row["message"], row["message"]]

    assert Enum.map(Enum.take(data["records"], -2), & &1["level"]) == ~w(error warning)

    assert %{"overwritten" => 4979, "dropped" => 0, "partial" => true, "gaps" => ["overwritten"]} =
             data["coverage"]

    assert {:ok, %{"records" => [_], "coverage" => %{"overwritten" => 99}}} =
             Store.page(%{"source" => "telemetry"}, deadline())

    assert {:ok, %{"sources" => [%{"overwritten" => 4979}, %{"overwritten" => 99}]}} =
             Store.status()
  end

  test "concurrent drains account for every offer exactly once" do
    start_supervised!({Store, pending: 8})
    row = record()

    tasks =
      for n <- 1..4,
          do:
            Task.async(fn ->
              for i <- 1..500, do: :ok = Store.offer(%{row | "message" => "#{n}-#{i}"})
            end)

    for _ <- 1..20, do: Store.status()
    Enum.each(tasks, &Task.await/1)
    assert {:ok, %{"sources" => [%{"overwritten" => lost} | _]}} = Store.status()
    records = all_pages(%{"limit" => 100})
    messages = Enum.map(records, & &1["message"])
    assert length(messages) == MapSet.size(MapSet.new(messages))
    assert length(records) + lost == 2000
  end

  defp all_pages(params, acc \\ []) do
    data = page(params)
    records = acc ++ data["records"]

    case data["next_cursor"] do
      nil -> records
      cursor -> all_pages(Map.put(params, "cursor", cursor), records)
    end
  end

  test "byte cuts preserve all rows and exact filters" do
    start_supervised!(Store)
    row = %{record() | "message" => String.duplicate("é", 1024)}
    for _ <- 1..30, do: Store.offer(row)

    params = %{
      "limit" => 100,
      "since" => row["at"],
      "until" => row["at"],
      "level" => "info",
      "correlation_id" => "req_7"
    }

    first = page(params)
    assert "byte_limit" in first["coverage"]["gaps"]
    second = page(Map.put(params, "cursor", first["next_cursor"]))

    assert Enum.map(first["records"] ++ second["records"], & &1["id"]) ==
             Enum.map(30..1//-1, &"l_#{&1}")

    assert page(%{"level" => "error"})["records"] == []
  end

  test "owner death invalidates the ingress and all retained data" do
    owner = start_supervised!(Store, restart: :temporary)
    :ok = Store.offer(record())
    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
    assert {:error, :unavailable} = Store.offer(record())
    assert {:error, :unavailable} = Store.status()
  end
end
