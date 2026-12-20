defmodule GoodBase.IntervalWorkerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias GoodBase.IntervalWorker

  defp start_worker(run, opts \\ []) do
    name = :"interval_worker_#{System.unique_integer([:positive])}"

    opts = Keyword.merge([name: name, run: run, label: "Example", interval_ms: 10], opts)
    start_supervised!(%{id: name, start: {IntervalWorker, :start_link, [opts]}})
  end

  test "runs the function once per interval" do
    test = self()
    start_worker(fn -> send(test, :ran) end)

    assert_receive :ran, 1_000
    assert_receive :ran, 1_000
  end

  test "does not run before the first interval" do
    test = self()
    start_worker(fn -> send(test, :ran) end, interval_ms: 60_000)

    refute_receive :ran, 50
  end

  test "a run that fails is logged without its exception and the timer continues" do
    test = self()
    counter = :counters.new(1, [])

    log =
      capture_log(fn ->
        start_worker(fn ->
          :counters.add(counter, 1, 1)
          if :counters.get(counter, 1) == 1, do: raise("secret detail")
          send(test, :ran_again)
        end)

        assert_receive :ran_again, 1_000
      end)

    assert log =~ "Example run failed"
    refute log =~ "secret detail"
  end

  test "throws and exits are logged and the timer continues" do
    test = self()
    counter = :counters.new(1, [])

    log =
      capture_log(fn ->
        start_worker(fn ->
          :counters.add(counter, 1, 1)

          case :counters.get(counter, 1) do
            1 -> throw(:oops)
            2 -> exit(:oops)
            _ -> send(test, :ran_again)
          end
        end)

        assert_receive :ran_again, 1_000
      end)

    assert log =~ "Example run failed"
  end

  for kind <- [:throw, :exit] do
    test "one #{kind} logs one failure line without its reason" do
      test = self()
      counter = :counters.new(1, [])
      label = "Failing #{unquote(kind)}"

      log =
        capture_log(fn ->
          start_worker(
            fn ->
              :counters.add(counter, 1, 1)

              if :counters.get(counter, 1) == 1,
                do: apply(:erlang, unquote(kind), ["private-#{unquote(kind)}-reason"])

              send(test, :ran_again)
            end,
            label: label
          )

          assert_receive :ran_again, 1_000
        end)

      assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ label))
      assert line =~ "#{label} run failed"
      refute log =~ "private-#{unquote(kind)}-reason"
    end
  end

  test "an unknown message does not stop the process" do
    pid = start_worker(fn -> :ok end, interval_ms: 60_000)

    send(pid, :unexpected)

    assert :sys.get_state(pid)
    assert Process.alive?(pid)
  end
end
