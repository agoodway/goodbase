defmodule GoodBase.Support.PluginTest do
  use ExUnit.Case, async: true

  alias GoodBase.Support.{Application, Plugin}
  alias GoodBase.Support.Reminders.{DeliverJob, SweepJob}

  test "native admission cannot duplicate the umbrella runtime" do
    assert Code.ensure_loaded?(Plugin)
    assert_raise ArgumentError, ~r/OTP application owner/, fn -> Plugin.registrations() end
  end

  test "both reminder jobs share the existing named workload" do
    assert Application.workloads() == [{:goodbase_support, :reminders}]

    assert Plugin.definitions() == %{
             dynamic: [{SweepJob, [scope: :installation]}, {DeliverJob, [scope: :installation]}],
             jobs: [],
             flows: []
           }
  end
end
