defmodule GoodBase.Runtime.HookAdoptionTest do
  use ExUnit.Case, async: false
  import GoodBase.TestEnv
  alias GoodBase.Authorization.Catalog
  alias GoodBase.Runtime.Production.Access.Permissions
  alias GoodBase.RuntimeWeb.{ApiRouter, Ingress}
  alias GoodBaseWeb.Plugs.EndpointPlugs

  defmodule Neighbor do
    def key, do: "neighbor"
    def name, do: "Downstream"
    def permissions, do: []
  end

  test "production ingress, both permissions and the optional Issues bridge follow app selection" do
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

    key = :extra_permission_features
    put_env_on_exit(:goodbase, key, Application.fetch_env!(:goodbase, key))
    merge_keyword_env(:goodbase, key, downstream: Neighbor)
    assert Enum.count(Catalog.features(), &(&1 == Permissions)) == 1
    assert "runtime:inspect" in Catalog.names()
    assert "runtime:incidents" in Catalog.names()
    merge_keyword_env(:goodbase, key, runtime: false)
    refute "runtime:inspect" in Catalog.names()
    refute "runtime:incidents" in Catalog.names()
    assert Neighbor in Catalog.features()
  end
end
