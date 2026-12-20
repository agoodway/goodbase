defmodule GoodBase.Runtime.Diagnostics.EqualityTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Diagnostics.Equality
  alias GoodBase.Runtime.Observation.{Cut, Event, Repo}

  @sql "SELECT 'canary' FROM accounts WHERE id = $1"
  @labels %{{"db.query", "repo"} => MapSet.new(["GoodBase.Repo"])}

  setup do
    save = fixture("events/save.json")
    policy = Equality.enable_local(save["epoch"])
    %{policy: policy, save: save, cut: selected_cut(save)}
  end

  test "three selected reads form one scoped group across different binds", ctx do
    %{policy: policy, cut: cut, save: save} = ctx
    window = %{cut | selector: :window, match: :window, observation_id: save["window"]}

    rows =
      for event <- save["events"],
          event["attrs"]["operation"] == "SELECT",
          do: commit(event, policy, cut.epoch)

    labels = Enum.map(rows, &Equality.fingerprint(policy, cut, &1, :allowed))
    assert Enum.count(labels, &is_nil/1) == 1

    assert [{label, count}] =
             labels |> Enum.reject(&is_nil/1) |> Enum.frequencies() |> Map.to_list()

    finding =
      Enum.find(fixture("facts/save.diagnostics.json")["findings"], &(&1["code"] == "db.repeat"))

    assert count == finding["count"]
    assert label =~ ~r/\Aq_[0-9a-f]{32}\z/

    assert [other] =
             Enum.uniq(Enum.map(rows, &Equality.fingerprint(policy, window, &1, :allowed)))

    assert is_binary(other) and other != label

    for row <- rows do
      assert {:ok, public} = Event.public(row)
      assert row.bytes == byte_size(Jason.encode!(public)) + 32
      refute :erlang.term_to_binary(row) =~ "canary"
      refute :erlang.term_to_binary(public) =~ row.equality
      refute inspect(row) =~ "equality:"
      refute label == "q_" <> Base.encode16(binary_part(row.equality, 0, 16), case: :lower)
    end

    refute inspect(policy) =~ "secret:"
  end

  test "no label for denied, disabled, stale, missing, open or erroneous evidence", ctx do
    %{policy: policy, cut: cut} = ctx

    event =
      Enum.find(
        ctx.save["events"],
        &(&1["root_id"] == cut.match.root_id and &1["attrs"]["operation"] == "SELECT")
      )

    row = commit(event, policy, cut.epoch)
    assert is_binary(Equality.fingerprint(policy, cut, row, :allowed))
    assert is_nil(Equality.fingerprint(policy, cut, row, :denied))
    assert is_nil(Equality.fingerprint(:disabled, cut, row, :allowed))
    assert is_nil(Equality.fingerprint(policy, %{cut | state: :open}, row, :allowed))
    denied = %{cut | coverage: %{cut.coverage | disabled: [:equality]}}
    assert is_nil(Equality.fingerprint(policy, denied, row, :allowed))
    assert is_nil(Equality.fingerprint(policy, cut, %{row | equality: nil}, :allowed))
    assert is_nil(Equality.fingerprint(policy, cut, %{row | epoch: "stale"}, :allowed))
    failed = put_in(row.payload["attrs"]["result"], "error")
    assert is_nil(Equality.fingerprint(policy, cut, failed, :allowed))
  end

  test "exact bytes, Repo identity and fresh epoch secrets separate capture keys", ctx do
    policy = ctx.policy

    assert {"SELECT", {:epoch_hmac, <<key::binary-size(32)>>}} =
             Equality.project(policy, GoodBase.Repo, @sql)

    refute key == :crypto.hash(:sha256, @sql)

    for {p, repo, sql} <- [
          {policy, OtherRepo, @sql},
          {policy, GoodBase.Repo, @sql <> " "},
          {policy, GoodBase.Repo, String.downcase(@sql)},
          {Equality.enable_local(ctx.cut.epoch), GoodBase.Repo, @sql}
        ] do
      assert {"SELECT", {:epoch_hmac, other}} = Equality.project(p, repo, sql)
      refute other == key
    end
  end

  test "capture defaults off and malformed or oversized inputs preserve counts", ctx do
    assert :disabled = Equality.enable_local("invalid")
    times = %{total_time: 0}

    assert {:ok, %{"operation" => "SELECT"}, 0, ["equality_unavailable"], :disabled} =
             Repo.project(times, metadata(@sql))

    limit = "SELECT " <> String.duplicate("x", 16_384 - 7)
    assert {:ok, _, 0, [], {:epoch_hmac, _}} = Repo.project(times, metadata(limit), ctx.policy)

    for sql <- [
          limit <> "x",
          nil,
          <<255>>,
          "SELECT",
          "SELECT ;",
          "SELECT 1; SELECT 2",
          "SELECT " <> <<0>>,
          ["canary"]
        ] do
      assert {:ok, %{"operation" => "other"}, 0, ["equality_unavailable"], :disabled} =
               Repo.project(times, metadata(sql), ctx.policy)
    end

    for sql <- ["BEGIN", "UPDATE users SET name = $1"] do
      assert {:ok, _, 0, [], :disabled} = Repo.project(times, metadata(sql), ctx.policy)
    end
  end

  defp commit(event, policy, epoch) do
    times = %{total_time: native(12_000), query_time: native(11_000), decode_time: native(1000)}
    data = Map.put(metadata(@sql), :params, [event["seq"]])

    project =
      Repo.callback(
        [:goodbase, :repo, :query],
        %{[:goodbase, :repo, :query] => %{GoodBase.Repo => "GoodBase.Repo"}},
        policy
      )

    assert {:ok, attrs, 12_000, [], equality} = project.(times, data)
    assert attrs == event["attrs"]
    assert {:ok, staged} = Event.stage(epoch, Map.delete(event, "seq"), @labels, equality)
    assert {:ok, row} = Event.commit(staged, epoch, String.to_integer(event["seq"]))
    row
  end

  defp selected_cut(save) do
    trial = save["selected"]
    bounds = save["bounds"]

    %Cut{
      runtime_id: save["runtime_id"],
      epoch: save["epoch"],
      observation_id: trial["observation_id"],
      state: :sealed,
      selector: %{
        view_id: trial["selector"]["view_id"],
        view: trial["selector"]["view"],
        event: "save"
      },
      match: %{
        root_id: trial["root_id"],
        root_event_id: trial["root_event_id"],
        start_us: bounds["open_us"]
      },
      bounds: %{
        open_us: bounds["open_us"],
        close_us: bounds["close_us"],
        seal_us: bounds["seal_us"],
        after_seq: String.to_integer(bounds["after_seq"]),
        stop_seq: String.to_integer(bounds["stop_seq"]),
        through_seq: String.to_integer(bounds["through_seq"])
      },
      coverage: %{
        state: :covered,
        enabled: [:db, :equality],
        disabled: [],
        policy: "local-v1",
        gaps: [],
        limitations: [],
        trace: :clear
      }
    }
  end

  defp native(us), do: System.convert_time_unit(us, :microsecond, :native)

  defp metadata(sql),
    do: %{
      repo: GoodBase.Repo,
      type: :ecto_sql_query,
      query: sql,
      result: {:ok, %{rows: [["canary"]]}}
    }

  defp fixture(path),
    do: Path.expand("../../../fixtures/" <> path, __DIR__) |> File.read!() |> Jason.decode!()
end
