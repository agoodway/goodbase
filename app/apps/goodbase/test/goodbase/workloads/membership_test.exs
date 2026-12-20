defmodule GoodBase.Workloads.MembershipTest do
  use ExUnit.Case, async: true

  alias GoodBase.{TestPeer, Workloads, WorkloadsPeer}

  @key {:pools, :small}

  test "boot selection survives withdrawal but becomes unknown across a partition" do
    with_node("none", fn observer ->
      with_node("pools:small", fn host ->
        events = TestPeer.call(observer, WorkloadsPeer, :observe, [])
        TestPeer.connect(observer, host)
        selected = %{observer.node => MapSet.new(), host.node => MapSet.new([@key])}
        assert TestPeer.call(observer, Workloads, :selected_by_node, []) == selected
        assert TestPeer.call(observer, Workloads, :providers, []) == %{}

        first = TestPeer.call(host, WorkloadsPeer, :advertise, [])
        assert_event(observer, events, :join, first)
        second = TestPeer.call(host, WorkloadsPeer, :advertise, [])
        assert_event(observer, events, :join, second)
        assert %{@key => providers} = TestPeer.call(observer, Workloads, :providers, [])
        assert Enum.sort(providers) == Enum.sort([first, second])

        for provider <- [first, second] do
          TestPeer.call(host, WorkloadsPeer, :drain, [provider])
          assert_event(observer, events, :leave, provider)
        end

        assert TestPeer.call(observer, Workloads, :providers, []) == %{}
        assert TestPeer.call(observer, Workloads, :selected_by_node, []) == selected

        provider = TestPeer.call(host, WorkloadsPeer, :advertise, [])
        assert_event(observer, events, :join, provider)
        TestPeer.disconnect(observer, host)
        assert_event(observer, events, :leave, provider)
        assert TestPeer.call(observer, Workloads, :providers, []) == %{}

        assert TestPeer.call(observer, Workloads, :selected_by_node, [Map.keys(selected)]) ==
                 Map.put(selected, host.node, :unknown)

        assert TestPeer.call(observer, Node, :list, []) == []

        TestPeer.connect(observer, host)
        assert_event(observer, events, :join, provider)
        assert TestPeer.call(observer, Workloads, :providers, []) == %{@key => [provider]}
        assert TestPeer.call(observer, Workloads, :selected_by_node, []) == selected
      end)
    end)
  end

  defp with_node(selector, fun) do
    config = [
      active_apps: [:pools],
      extra_workloads: [pools: UserApp.Pools],
      workload_selector: selector
    ]

    TestPeer.with_peer([goodbase: config], fn peer ->
      :ok = TestPeer.call(peer, WorkloadsPeer, :boot, [])
      fun.(peer)
    end)
  end

  defp assert_event(observer, events, action, provider) do
    assert TestPeer.call(observer, WorkloadsPeer, :next_event, [events]) ==
             {[:goodbase, :workloads, action], %{count: 1},
              %{workload: @key, provider: provider, source_node: node(provider)}}
  end
end
