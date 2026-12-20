defmodule GoodBase.Runtime.Tracing.ManagerTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Tracing.Manager

  @request %{
    "observation_id" => "obs_" <> String.duplicate("a", 32) <> "_" <> String.duplicate("b", 32),
    "process_id" => "pr_" <> String.duplicate("c", 32),
    "mfas" => ["Thing.ok?/1", "Thing.go!/0"],
    "request_id" => "req_1"
  }

  test "closed control schemas and deterministic defaults" do
    assert :ignore = Manager.start_link([])

    assert {:ok,
            %{
              "max_events" => 100,
              "duration_ms" => 5000,
              "mfas" => ["Thing.go!/0", "Thing.ok?/1"]
            }} =
             Manager.normalize("trace.start", @request)

    for override <- [
          %{"view_id" => nil},
          %{"view_id" => "lv_" <> String.duplicate("d", 32)},
          %{"request_id" => String.duplicate("a", 65)},
          %{"raw" => true},
          %{"duration_ms" => 99},
          %{"duration_ms" => 15_001},
          %{"max_events" => 501},
          %{"max_events" => 1.0},
          %{"mfas" => ["Thing.*"]},
          %{"mfas" => [<<255>>]},
          %{"mfas" => []},
          %{"mfas" => [Thing]},
          %{"modules" => List.duplicate("Thing", 15)},
          %{"mfas" => [], "modules" => List.duplicate(String.duplicate("A", 256), 16)},
          %{"modules" => ["Thing.go/1"]},
          %{"modules" => [String.duplicate("A", 257)]},
          %{"mfas" => ["Thing.go/256"]}
        ] do
      assert {:error, _} = Manager.normalize("trace.start", Map.merge(@request, override))
    end

    for op <- Manager.operations() do
      assert {:error, :forbidden} = Manager.handle(%{}, op, %{})
      refute Manager.valid?(op, %{})
    end
  end

  test "integrates real isolated sessions and trusted source lookups in a disposable VM" do
    if System.otp_release() in ["27", "28"] do
      paths =
        Enum.flat_map(
          [Manager, GoodBase.TimeZone, Jason],
          &["-pa", Path.dirname(:code.which(&1))]
        )

      script = Path.join(__DIR__, "manager/probe_helper.exs")

      args =
        ["--erl", "+S 2:2"] ++ paths ++ [script, Path.expand("../../../../../../..", __DIR__)]

      {output, status} =
        System.cmd(System.find_executable("elixir"), args, stderr_to_stdout: true)

      assert status == 0, output
      assert output =~ ~r/0 failures|[0-9]+ passed/
      refute output =~ "SECRET_CANARY"
    end
  end
end
