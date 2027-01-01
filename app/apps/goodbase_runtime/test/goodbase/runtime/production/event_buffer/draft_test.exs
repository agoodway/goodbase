defmodule GoodBase.Runtime.Production.EventBuffer.DraftTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Observation.Event
  alias GoodBase.Runtime.Production.EventBuffer.Draft

  @max 9_223_372_036_854_775_807
  # A century short of the last year DateTime can format: 18 digits, the widest elapsed time.
  @elapsed 250_000_000_000_000_000
  @root "root_" <> String.duplicate("a", 32)
  @span "sp_" <> String.duplicate("b", 32)
  @emitter "em_" <> String.duplicate("c", 32)
  @event "ev_" <> String.duplicate("d", 32)
  @action String.duplicate("A", 96)
  @frame %{root: @root, span: @span, emitter: @emitter, seq: @max}

  setup do
    events = :ets.new(__MODULE__, [])

    for module <- ["View", "Component"],
        do: :ets.insert(events, {{:event, :all, {module, "save"}}, @action, nil})

    Process.put(:events, events)
    :ok
  end

  test "inspecting a draft shows only its byte reservation" do
    for input <- queries() ++ callbacks() do
      {:ok, %Draft{bytes: bytes} = draft, _} = project(input, 1024)

      assert inspect(draft, limit: :infinity, printable_limit: :infinity) ==
               "#GoodBase.Runtime.Production.EventBuffer.Draft<bytes: #{bytes}, ...>"
    end
  end

  test "query reservations cover every operation, result and timing shape at full width" do
    assert_reserved(queries())
  end

  test "callback reservations cover the longest action in every source and phase" do
    assert_reserved(callbacks())
  end

  defp assert_reserved(inputs) do
    for input <- inputs do
      assert {:ok, %Draft{bytes: bound} = draft, source} = project(input, 1024)
      assert {:ok, %Event{} = row} = Draft.materialize(draft, handle(1024))
      assert row.payload["mono_us"] >= @elapsed
      assert row.bytes == encoded(row)

      assert row.bytes <= bound,
             "#{row.bytes} bytes exceed the #{bound} reserved: #{inspect(input)}"

      # The reservation is admitted at its own size. One byte less needs the exact charge.
      assert {:ok, %Draft{}, ^source} = project(input, bound)
      assert {:ok, %Event{} = exact, ^source} = project(input, bound - 1)
      assert exact.bytes == encoded(exact)
      assert exact.bytes == row.bytes
    end
  end

  defp project(input, limit), do: Draft.project(handle(limit), @root, @frame, 0, input)

  defp handle(limit) do
    %{
      bindings: Process.get(:events),
      settings: :all,
      epoch: "ep_" <> String.duplicate("e", 32),
      ingress: %{origin_native: System.monotonic_time() - native(@elapsed)},
      limits: %{event_bytes: limit}
    }
  end

  defp encoded(row), do: byte_size(Jason.encode!(Map.put(row.payload, "seq", "#{@max}")))

  defp queries do
    parts = Map.new([:queue_time, :query_time, :decode_time, :idle_time], &{&1, native(@max)})

    for sql <-
          ["SELECT 1", "INSERT", "UPDATE", "DELETE", "BEGIN", "COMMIT", "ROLLBACK"] ++
            ["SAVEPOINT", "RELEASE", "VACUUM"],
        result <- [{:ok, nil}, {:error, nil}, nil],
        timings <- [parts, Map.put(parts, :total_time, native(@max))] do
      metadata = %{type: :ecto_sql_query, repo: GoodBase.Repo, query: sql, result: result}
      {:query, timings, metadata}
    end
  end

  defp callbacks do
    for source <- [
          {:live_view, "View", "save"},
          {:live_component, "Component", "save"}
        ],
        {phase, us, id} <- [
          {:start, nil, nil},
          {:stop, @max, nil},
          {:exception, @max, nil},
          {:exception, @max, @event}
        ],
        do: {source, phase, us, id}
  end

  defp native(us), do: System.convert_time_unit(us, :microsecond, :native)
end
