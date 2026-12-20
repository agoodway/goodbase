defmodule GoodBase.Webhooks.PackageTest do
  use ExUnit.Case, async: true

  alias GoodBase.Webhooks.{Plugin, Supervisor}

  test "the umbrella cannot also admit the package owner" do
    assert_raise ArgumentError, ~r/already has an OTP application owner/, &Plugin.registrations/0
    assert Plugin.available?()
  end

  test "both startup paths share the four original dynamic queues" do
    assert %{jobs: [], flows: [], dynamic: entries} = Plugin.definitions()
    assert Keyword.keys(entries) == Supervisor.jobs()
    assert Enum.all?(entries, fn {_, options} -> options == [scope: :installation] end)

    assert Enum.map(Supervisor.jobs(), & &1.__pgflow_slug__()) ==
             [:webhook_deliver, :webhook_inbound_process, :webhook_sweep, :webhook_retention]
  end
end
