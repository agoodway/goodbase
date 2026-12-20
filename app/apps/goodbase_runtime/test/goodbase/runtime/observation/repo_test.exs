defmodule GoodBase.Runtime.Observation.RepoTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Observation.{Event, Repo}

  @labels %{{"db.query", "repo"} => MapSet.new(["GoodBase.Repo"])}

  test "the shared save preserves four completions, including checkout on BEGIN" do
    save = fixture("events/save.json")
    db = fixture("facts/save.diagnostics.json")["focus"]["db"]
    project = Repo.callback()

    rows =
      for event <- save["events"],
          event["root_id"] == save["selected"]["root_id"],
          event["kind"] == "db.query" do
        {query, times} =
          case event["attrs"]["operation"] do
            "BEGIN" ->
              {"begin",
               %{total_time: native(34_000), query_time: native(2000), queue_time: native(32_000)}}

            "SELECT" ->
              {"SELECT secret FROM accounts WHERE id = $1",
               %{
                 total_time: native(12_000),
                 query_time: native(11_000),
                 decode_time: native(1000)
               }}
          end

        assert {:ok, attrs, duration, flags, :disabled} = project.(times, metadata(query))
        assert attrs == event["attrs"]
        assert duration == event["duration_us"]
        payload = event |> Map.delete("seq") |> Map.put("attrs", attrs) |> Map.put("flags", flags)
        assert {:ok, row} = Event.stage(save["epoch"], payload, @labels)
        refute :erlang.term_to_binary(row) =~ "secret"
        row.payload
      end

    assert length(rows) == db["completions"]
    assert Enum.sum(Enum.map(rows, & &1["duration_us"])) == db["total_us"]["sum"]
    assert for(%{"attrs" => %{"queue_us" => wait}} <- rows, do: wait) == [db["queue_us"]["sum"]]
  end

  test "only the registered event, type and repo pair is projected" do
    data = metadata("COMMIT")
    event = [:custom, :query]
    registrations = %{event => %{GoodBase.Repo => "primary"}}
    project = Repo.callback(event, registrations)
    assert {:ok, %{"repo" => "primary"}, _, _, _} = project.(%{}, data)
    assert :ignore = Repo.callback(event).(%{}, data)
    assert :ignore = project.(%{}, %{data | repo: OtherRepo})
    assert :ignore = project.(%{}, %{data | type: :other})
    assert :ignore = project.(%{}, nil)
  end

  test "measured zero and idle remain distinct from absent and invalid samples" do
    times = %{
      total_time: native(11) - 1,
      queue_time: 0,
      idle_time: native(70),
      query_time: -1,
      decode_time: 1.2
    }

    data = %{metadata("ROLLBACK") | result: {:error, RuntimeError.exception("secret")}}
    assert {:ok, attrs, 10, [], :disabled} = Repo.project(times, data)

    assert attrs == %{
             "repo" => "GoodBase.Repo",
             "operation" => "ROLLBACK",
             "result" => "error",
             "idle_us" => 70,
             "queue_us" => 0
           }

    for times <- [nil, %{}, %{total_time: -1}, %{total_time: Integer.pow(2, 100)}] do
      assert {:ok, %{"result" => "unknown"}, nil, ["timing_missing"], :disabled} =
               Repo.project(times, %{data | result: {:unexpected, "secret"}})
    end
  end

  test "recognizes only bounded, standalone leading tokens" do
    for op <- ~w(SELECT INSERT UPDATE DELETE BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE) do
      assert {:ok, %{"operation" => ^op}, _, _, _} =
               Repo.project(%{}, metadata("\t\n " <> String.downcase(op) <> " x;"))
    end

    for query <- [
          nil,
          [],
          "SELECTED",
          "SELECT$1",
          "SELECT 1; DELETE FROM x",
          "-- secret\nSELECT 1",
          "SELECT /* secret */ 1",
          "WITH x",
          "SELECT " <> <<255>>,
          "SELECT " <> String.duplicate("x", 16_378)
        ] do
      assert {:ok, %{"operation" => "other"}, 0, ["equality_unavailable"], :disabled} =
               Repo.project(%{total_time: 0}, metadata(query))
    end
  end

  defp native(us), do: System.convert_time_unit(us, :microsecond, :native)

  defp metadata(query) do
    %{
      type: :ecto_sql_query,
      repo: GoodBase.Repo,
      query: query,
      result: {:ok, %{rows: [["secret"]]}},
      params: ["secret"],
      cast_params: ["secret"],
      source: "secret",
      stacktrace: [{__MODULE__, :secret, ["secret"], []}],
      options: [secret: true]
    }
  end

  defp fixture(path),
    do: Path.expand("../../../fixtures/" <> path, __DIR__) |> File.read!() |> Jason.decode!()
end
