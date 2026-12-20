defmodule GoodBase.Runtime.Tracing.BackendTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Tracing.Backend
  alias GoodBase.Runtime.Tracing.Backend.Session

  test "unknown releases and missing session APIs fail closed" do
    refute Session.supported?("26", :trace)
    refute Session.supported?("29", :trace)
    refute Session.supported?("27", NonexistentTrace)
    refute Session.supported?("28", Enum)
  end

  test "runs compatibility and pressure checks only in a disposable VM" do
    if System.otp_release() in ["27", "28"] do
      assert Backend.supported?()
      ebin = Backend |> :code.which() |> Path.dirname()
      script = Path.join(__DIR__, "backend/probe_helper.exs")
      args = ["--erl", "+S 4:4", "-pa", ebin, script]

      {output, status} =
        System.cmd(System.find_executable("elixir"), args, stderr_to_stdout: true)

      assert status == 0, output
      assert output =~ ~r/0 failures|[0-9]+ passed/
      refute output =~ "SECRET_CANARY"
    else
      refute Backend.supported?()
      assert Backend.start(%{}) == {:error, :unsupported_otp}
    end
  end
end
