defmodule GoodBase.Runtime.History.CaptureTest do
  use ExUnit.Case, async: false
  require Logger
  import ExUnit.CaptureLog
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Repo
  alias GoodBase.Runtime.History.{Capture, Fakes, LoggerHandler, Projection, TelemetryHandler}
  alias GoodBase.Runtime.Observation.{Cuts, Emitter, Store}
  alias GoodBase.Runtime.Observation.Repo, as: Query
  alias Swoosh.Adapters.Logger, as: MailLogger

  @secret "secret-canary"
  @router [:phoenix, :router_dispatch, :stop]

  defp capture do
    pid = self()
    start_supervised!({Capture, sink: fn row -> if self() == pid, do: send(pid, {:row, row}) end})
  end

  test "only simple lines, with approved metadata and no private values" do
    level = Logger.level()
    capture()
    assert level == Logger.level()

    capture_log(fn ->
      Logger.warning("checkout timeout", request_id: "req_7", private: %{authorization: @secret})
      Logger.warning(%{email: "user@example.com", password: @secret})
      Logger.warning("first\nsecond #{@secret}")
      Logger.warning("Authorization: Bearer #{@secret}")
      Logger.warning("Cookie: session=#{@secret}")
      Logger.warning("user@example.com")
    end)

    assert_receive {:row,
                    %{
                      "message" => "checkout timeout",
                      "correlation_id" => "req_7",
                      "fields" => %{}
                    }}

    for _ <- 1..3, do: assert_receive({:row, %{"message" => "[REDACTED]"}})
    refute_received {:row, _}
  end

  test "unsafe origins and reports are rejected before formatting or truncation" do
    event = %{
      level: :warning,
      meta: %{mfa: {__MODULE__, :example, 0}, domain: [:elixir]},
      msg: {:string, "safe"}
    }

    for mod <- [
          Ecto.Adapters.SQL,
          Swoosh.Adapters.Logger,
          DBConnection.Connection,
          Postgrex.Protocol
        ] do
      assert :drop = Projection.logger(put_in(event, [:meta, :mfa], {mod, :log, 1}))
    end

    assert :drop = Projection.logger(%{event | msg: {:string, <<255>>}})
    assert :drop = Projection.logger(%{event | msg: {:report, %{authorization: @secret}}})
    assert :drop = Projection.logger(%{event | msg: {:string, String.duplicate("x", 17_000)}})
    prefix = String.duplicate("a", 2043)

    assert {:ok, %{"message" => "[REDACTED]"}} =
             Projection.logger(%{event | msg: {:string, prefix <> " Bearer " <> @secret}})

    assert {:ok, %{"message" => text, "truncated" => true}} =
             Projection.logger(%{event | msg: {:string, prefix <> "✓✓✓"}})

    assert byte_size(text) <= 2048 and String.valid?(text)
  end

  test "subscriptions are exact and telemetry only projects approved scalars" do
    capture()

    assert Enum.sort(TelemetryHandler.events()) ==
             Enum.sort(Map.keys(Fakes.fixture("fields")["telemetry"]))

    :telemetry.execute(
      @router,
      %{duration: System.convert_time_unit(7, :microsecond, :native)},
      %{
        conn: %{status: 201, assigns: %{private: @secret}},
        route: "/private/" <> @secret,
        correlation_id: "req_7"
      }
    )

    assert_receive {:row, %{"fields" => fields, "correlation_id" => "req_7"}}
    assert fields == %{"duration_us" => 7, "status" => 201}

    :telemetry.execute([:phoenix, :router_dispatch, :exception], %{duration: 0}, %{
      reason: @secret,
      stacktrace: [@secret]
    })

    assert_receive {:row,
                    %{"event" => "phoenix.router_dispatch.exception", "fields" => timing} =
                      failure}

    assert timing == %{"duration_us" => 0}
    refute Jason.encode!(failure) =~ @secret

    :telemetry.execute([:goodbase, :jobs, :enqueue], %{}, %{
      label: :notification_deliver,
      body: @secret
    })

    assert_receive {:row, %{"fields" => %{"job" => "DeliverJob"}}}

    refute Enum.any?(
             :telemetry.list_handlers([:phoenix, :router_dispatch, :start]),
             &(&1.id == TelemetryHandler)
           )

    refute_received {:row, _}
  end

  test "attach rollback, normal detach and replacement after forced death" do
    assert {:error, _} = start_supervised({Capture, attach: fn _ -> {:error, :failed} end})
    refute LoggerHandler in :logger.get_handler_ids()
    pid = start_supervised!(Capture, restart: :temporary)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    capture()
    :telemetry.execute(@router, %{}, %{})
    assert_receive {:row, _}
    refute_received {:row, _}
    stop_supervised!(Capture)
    refute LoggerHandler in :logger.get_handler_ids()
    refute Enum.any?(:telemetry.list_handlers(@router), &(&1.id == TelemetryHandler))
  end

  test "sink failure, saturation and recursive logging are contained" do
    pid = self()

    start_supervised!(
      {Capture,
       sink: fn row ->
         send(pid, {:row, row})
         Logger.warning("nested")
         if row["source"] == "logger", do: raise(@secret), else: {:error, :busy}
       end}
    )

    capture_log(fn ->
      Logger.warning("outer")
      :telemetry.execute(@router, %{}, %{})
    end)

    assert_received {:row, %{"message" => "outer"}}
    assert_received {:row, %{"source" => "telemetry"}}
    refute_received {:row, _}
  end

  test "real Ecto, mail and suppressed queries alongside a window observation" do
    :ok = Sandbox.checkout(Repo)
    start_supervised!(Store)
    labels = %{{"db.query", "repo"} => MapSet.new(["GoodBase.Repo"])}
    owner = self()
    project = Query.callback()

    owner_only_query = fn measurements, metadata ->
      if self() == owner, do: project.(measurements, metadata), else: :ignore
    end

    start_supervised!({Emitter, store: Store, repo: owner_only_query, labels: labels})
    runtime = "ri_" <> String.duplicate("a", 32)

    start_supervised!(
      {Cuts, store: Store, runtime_id: runtime, enabled: Emitter.health().enabled}
    )

    ctx = %{
      runtime_id: runtime,
      epoch: Store.checkpoint().epoch,
      principal: "test",
      deadline_us: 60_000_000
    }

    assert {:ok, _} =
             Cuts.open(ctx, %{selector: :window, ttl_ms: 10_000, grace_ms: 0, retry_digest: nil})

    capture()
    Task.async(fn -> Repo.query!("SELECT 2") end) |> Task.await()

    capture_log(fn ->
      email =
        Swoosh.Email.new(
          to: "user@example.com",
          text_body: "link\nhttps://example.com/" <> @secret
        )

      MailLogger.deliver(email, log_full_email: true, level: :warning)
      Repo.query!("SELECT $1::text", [@secret], log: false, telemetry_event: nil)
      refute_received {:row, _}
      Repo.query!("SELECT $1::text", [@secret], log: :warning)
      assert {:error, _} = Repo.query("SELECT 1/0", [], log: :warning)
    end)

    for _ <- 1..2 do
      assert_receive {:row,
                      %{"event" => "goodbase.repo.query", "fields" => %{"operation" => "SELECT"}} =
                        row}

      refute Jason.encode!(row) =~ @secret
    end

    refute_received {:row, _}
    checkpoint = drained()

    {:ok, batch} =
      Store.scan(%{
        epoch: checkpoint.epoch,
        after_seq: 0,
        through_seq: checkpoint.latest_seq,
        limit: 100
      })

    assert Enum.count(batch.rows, &(&1.payload["kind"] == "db.query")) == 2
  end

  defp drained do
    case Store.checkpoint() do
      %{pending: 0} = cp -> cp
      _ -> drained()
    end
  end
end
