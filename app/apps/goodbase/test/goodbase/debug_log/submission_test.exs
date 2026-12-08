defmodule GoodBase.DebugLog.SubmissionTest do
  use ExUnit.Case, async: false

  import GoodBase.DebugLogFixtures

  alias GoodBase.DebugLog
  alias GoodBase.DebugLog.{EchoHandler, RaisingHandler, Submission}
  alias GoodBase.DebugLog.Handlers.Generic

  @event [:my_app, :thing, :stop]

  setup :isolate_registry

  setup do
    Logger.metadata(request_id: nil)
  end

  defp echo(result), do: Submission.build(EchoHandler, [:t, :echo], %{}, %{result: result})

  describe "defaults" do
    test "an entry gets an id, the info level, no account, and now" do
      assert {:ok, attrs} = Submission.build(Generic, @event, %{duration: 5}, %{name: "a"})

      assert {:ok, _} = Ecto.UUID.cast(attrs.id)
      assert attrs.event == "my_app.thing.stop"
      assert attrs.level == "info"
      assert attrs.account_id == nil
      assert attrs.correlation_id == nil
      assert DateTime.diff(DateTime.utc_now(), attrs.occurred_at) in 0..5
      assert attrs.data == %{"measurements" => %{"duration" => 5}, "metadata" => %{"name" => "a"}}
    end

    test "the Logger request id is the default correlation id" do
      Logger.metadata(request_id: "req-1")

      assert {:ok, %{correlation_id: "req-1"}} = Submission.build(Generic, @event, %{}, %{})
    end

    test "a correlation id in metadata wins over the Logger request id" do
      Logger.metadata(request_id: "req-1")

      assert {:ok, %{correlation_id: "job-9"}} =
               Submission.build(Generic, @event, %{}, %{correlation_id: "job-9"})
    end
  end

  describe "a projection's own values" do
    test "are used when valid" do
      id = Ecto.UUID.generate()
      account_id = Ecto.UUID.generate()
      at = ~U[2026-12-01 10:00:00Z]

      assert {:ok, attrs} =
               echo(
                 {:ok,
                  %{
                    id: id,
                    level: :warning,
                    account_id: account_id,
                    correlation_id: "c",
                    occurred_at: at,
                    data: %{a: 1}
                  }}
               )

      assert %{id: ^id, level: "warning", account_id: ^account_id, correlation_id: "c"} = attrs
      assert attrs.occurred_at == ~U[2026-12-01 10:00:00.000000Z]
      assert attrs.data == %{"a" => 1}
    end

    test "a non-UUID account id is stored as nil" do
      for bad <- [42, "acme", %{id: 1}, nil, "sixteen-byte-str"] do
        assert {:ok, %{account_id: nil}} =
                 Submission.build(Generic, @event, %{}, %{account_id: bad})
      end
    end

    test "a non-string correlation id is stored as nil" do
      for bad <- [42, :job, %{id: 1}, <<255, 254>>] do
        assert {:ok, %{correlation_id: nil}} =
                 Submission.build(Generic, @event, %{}, %{correlation_id: bad})
      end
    end

    test "a correlation id is cut to 255 characters" do
      assert {:ok, %{correlation_id: correlation_id}} =
               Submission.build(Generic, @event, %{}, %{
                 correlation_id: String.duplicate("é", 300)
               })

      assert correlation_id == String.duplicate("é", 255)
    end

    test "data is sanitised with the registered redact keys" do
      :ok = DebugLog.register(redact_keys: ["ssn"])

      assert {:ok, %{data: %{"metadata" => metadata}}} =
               Submission.build(Generic, @event, %{}, %{ssn: "1", token: "t", pid: self()})

      assert metadata == %{
               "ssn" => "[REDACTED]",
               "token" => "[REDACTED]",
               "pid" => inspect(self())
             }
    end
  end

  describe "results other than a valid projection" do
    test ":ignore and a handler's error code pass through" do
      assert echo(:ignore) == :ignore
      assert echo({:error, :not_interesting}) == {:error, :not_interesting}
    end

    test "a raising handler is :invalid" do
      assert {:error, :invalid} = Submission.build(RaisingHandler, [:t, :raise], %{}, %{})
    end

    test "a wrong shape is :invalid" do
      for bad <- [
            nil,
            :ok,
            {:ok, :not_a_map},
            {:ok, %{}},
            {:ok, %{data: "text"}},
            {:ok, %{data: [a: 1]}},
            {:ok, %{data: %{}, level: :fatal}},
            {:ok, %{data: %{}, level: "info"}},
            {:ok, %{data: %{}, id: "not-a-uuid"}},
            {:ok, %{data: %{}, occurred_at: "yesterday"}},
            {:error, "a string"}
          ] do
        assert echo(bad) == {:error, :invalid}, "expected :invalid for #{inspect(bad)}"
      end
    end

    test "data over max_bytes is :too_large" do
      big = for i <- 1..100, into: %{}, do: {"k#{i}", String.duplicate("x", 4000)}
      assert {:error, :too_large} = Submission.build(Generic, @event, %{}, big)
    end
  end
end
