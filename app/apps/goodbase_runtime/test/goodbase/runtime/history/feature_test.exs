defmodule GoodBase.Runtime.History.FeatureTest do
  use ExUnit.Case, async: false

  import GoodBase.Runtime.History.Fakes, only: [fixture: 1]

  alias GoodBase.Runtime.Contract.{Envelope, Features}
  alias GoodBase.Runtime.History
  alias GoodBase.Runtime.History.Store

  defp context do
    %{
      profile: :dev_local,
      principal: :same_uid,
      grants: MapSet.new(["history.v1"]),
      deadline_ms: System.monotonic_time(:millisecond) + 1000
    }
  end

  test "the four public operations validate the shared projections" do
    assert History.operations() == ~w(history.status history.page history.get history.context)
    assert {:ok, _} = Features.bind([{"history.v1", History}])

    for name <- ~w(status page get context) do
      %{"request" => req, "response" => res} = fixture("valid")[name]
      op = req["operation"]
      assert {:ok, _} = History.normalize(op, req["params"])
      assert History.valid?(op, res["data"])
      refute History.valid?(op, Map.put(res["data"], "sql", "bad"))

      assert {:error, :invalid_request} =
               History.normalize(op, Map.put(req["params"], "sql", "bad"))

      assert {:error, :access_denied} =
               History.handle(%{context() | grants: MapSet.new()}, op, req["params"])
    end

    for name <- ~w(unsafe_keys oversized_row unknown_operation) do
      res = fixture("invalid")[name]["response"]
      refute History.valid?(res["operation"], res["data"])
    end
  end

  test "a sparse scan can resume before a matching row is found" do
    page = fixture("valid")["page"]["response"]["data"]
    assert History.valid?("history.page", %{page | "records" => []})
    assert Enum.sort(Store.events()) == History.Page.telemetry_events()

    for {event, fields} <- fixture("fields")["telemetry"] do
      assert History.Page.allowed_fields(event) == fields
    end
  end

  test "bounds and source-specific filters are checked before dispatch" do
    assert {:ok, %{"limit" => 20}} = History.normalize("history.page", %{"source" => "debug"})

    for params <- [
          %{"since" => "2026-02-29T00:00:00Z"},
          %{"until" => "2026-02-28"},
          %{"since" => "2026-01-02T00:00:00Z", "until" => "2026-01-01T12:00:00Z"},
          %{"limit" => 101},
          %{"cursor" => String.duplicate("A", 2049)},
          %{"limit" => 1.5},
          %{"account_id" => Ecto.UUID.generate()},
          %{"source" => "telemetry", "level" => "debug"}
        ] do
      assert {:error, :invalid_request} =
               History.normalize("history.page", Map.put_new(params, "source", "logger"))
    end

    for id <- ["l_0", "l_-1", "t_2", String.duplicate("l_1", 100)] do
      assert {:error, :invalid_request} =
               History.normalize("history.get", %{"source" => "logger", "id" => id})
    end

    assert {:error, :invalid_request} =
             History.normalize(
               "history.context",
               fixture("valid")["context_error"]["request"]["params"]
             )

    assert {:error, :timeout} =
             History.handle(
               %{context() | deadline_ms: System.monotonic_time(:millisecond)},
               "history.status",
               %{}
             )
  end

  test "escaped rows resume after the last returned record and fit the actual frame" do
    start_supervised!({Store, []})
    %{"request" => request, "response" => response} = fixture("valid")["page"]

    record =
      hd(response["data"]["records"])
      |> Map.delete("id")
      |> Map.put("message", String.duplicate("✓\n\"", 390))

    for _ <- 1..40, do: assert(:ok = Store.offer(record))
    await_publication(100)
    {:ok, features} = Features.bind([{"history.v1", History}])

    meta = %{
      runtime_id: request["runtime_id"],
      worktree_id: request["worktree_id"],
      captured_at: response["captured_at"],
      duration_ms: 1,
      features: features
    }

    params = %{"source" => "logger", "limit" => 100}
    assert {:ok, page, gaps} = History.handle(context(), "history.page", params)
    assert {:ok, envelope} = Envelope.success(%{request | "params" => params}, meta, page, gaps)
    assert byte_size(Jason.encode!(envelope)) <= 65_536
    assert length(page["records"]) in 1..39
    resume = Map.put(params, "cursor", page["next_cursor"])
    assert {:ok, next, _} = History.handle(context(), "history.page", resume)
    assert hd(next["records"])["id"] == "l_#{40 - length(page["records"])}"

    assert {:error, :invalid_cursor} =
             History.handle(context(), "history.page", Map.put(resume, "level", "error"))

    assert {:error, _} =
             History.handle(
               context(),
               "history.page",
               Map.update!(resume, "cursor", &(&1 <> "x"))
             )
  end

  defp await_publication(0), do: flunk("store failed to publish")

  defp await_publication(attempts) do
    case History.handle(context(), "history.get", %{"source" => "logger", "id" => "l_40"}) do
      {:ok, _, _} ->
        :ok

      _ ->
        Process.sleep(5)
        await_publication(attempts - 1)
    end
  end
end
