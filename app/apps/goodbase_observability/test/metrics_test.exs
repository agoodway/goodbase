defmodule GoodBase.Observability.MetricsTest do
  use ExUnit.Case, async: false

  alias GoodBase.{Features, Instrumentation}
  alias GoodBase.Observability.Metrics

  @stop [:goodbase, :operation, :stop]
  @exception [:goodbase, :operation, :exception]

  setup do
    Features.publish!()
    assert {:ok, _} = Features.slot("members.invite", 1)
    ref = :telemetry_test.attach_event_handlers(self(), [@stop, @exception])
    on_exit(fn -> :telemetry.detach(ref) end)
    %{ref: ref}
  end

  test "counts every core outcome and exceptions", %{ref: ref} do
    [stop, exception] = Metrics.metrics()

    for outcome <- Instrumentation.outcomes() do
      classify = [classify: fn _ -> outcome end]
      Instrumentation.operation(nil, "members.invite", classify, fn -> :ok end)
      assert_received {@stop, ^ref, _, %{outcome: ^outcome} = metadata}
      assert stop.keep.(metadata), "Metrics drops the core outcome #{inspect(outcome)}"
    end

    assert_raise RuntimeError, fn ->
      Instrumentation.operation(nil, "members.invite", fn -> raise "failure" end)
    end

    assert_received {@exception, ^ref, _, %{outcome: :exception} = metadata}
    assert exception.keep.(metadata)
    refute stop.keep.(%{metadata | outcome: :surprise})
  end
end
