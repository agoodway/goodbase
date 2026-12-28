defmodule GoodBase.Runtime.HookAdoptionTest do
  use ExUnit.Case, async: false
  alias GoodBase.Authorization.Catalog
  alias GoodBase.RuntimeWeb.{ApiRouter, Ingress}
  alias GoodBaseWeb.Plugs.EndpointPlugs

  test "production ingress and the optional Issues bridge follow app selection" do
    assert [{Ingress, []}] ==
             Enum.filter(
               EndpointPlugs.configured_plugs(),
               &(elem(&1, 0) == Ingress)
             )

    assert Enum.count(GoodBaseWeb.ApiRouter.routers(), &(&1 == ApiRouter)) == 1
    sinks = Application.get_env(:goodbase_runtime, :extra_runtime_incident_sinks, [])

    if :goodbase_issues in Application.fetch_env!(:goodbase, :active_apps) do
      assert [local: GoodBase.Issues.IncidentSink] == sinks

      assert GoodBase.Runtime.Production.Collector.Callback ==
               Application.fetch_env!(:goodbase_issues, :trusted_failure_provider)
    else
      assert sinks == []
    end

    refute Enum.any?(Catalog.names(), &String.starts_with?(&1, "runtime:"))
  end
end
