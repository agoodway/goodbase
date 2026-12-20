defmodule GoodBase.Workloads.DiscoveryTest do
  use ExUnit.Case, async: false

  alias GoodBase.Workloads.Discovery

  test "repeated registration creates one membership and one join" do
    me = self()
    {ref, []} = Discovery.subscribe(:files)

    assert :ok = Discovery.register(:files)
    assert :ok = Discovery.register(:files)
    assert Discovery.members(:files) == [me]
    assert_received {^ref, :join, :files, [^me]}
    refute_received {^ref, :join, :files, _}

    assert :ok = Discovery.unregister(:files)
    assert Discovery.members(:files) == []
    assert :ok = Discovery.unregister(:files)
    refute Discovery.registered?(:files)
    refute Discovery.available?(:files)
  end

  test "application and named workload memberships are independent" do
    key = {:media, :storage}
    Discovery.register(key)
    refute Discovery.registered?(:media)
    refute Discovery.available?({:media, :processing})

    Discovery.register(:media)
    Discovery.unregister(key)
    assert Discovery.members(:media) == [self()]
    refute Discovery.available?(key)
  end

  test "a local workload remains available until its last provider exits" do
    key = {:files, :processing}
    first = start_provider(key)
    second = start_provider(key)
    {ref, providers} = Discovery.subscribe(key)
    assert Enum.sort(providers) == Enum.sort([first, second])

    assert :ok = Discovery.unregister(key)
    assert Enum.sort(Discovery.members(key)) == Enum.sort([first, second])
    assert Discovery.nodes(key) == [node()]

    Process.exit(first, :kill)
    assert_receive {^ref, :leave, ^key, [^first]}
    assert Discovery.members(key) == [second]
    assert Discovery.registered?(key)
    assert Discovery.available?(key)

    Process.exit(second, :kill)
    assert_receive {^ref, :leave, ^key, [^second]}
    assert Discovery.members(key) == []
    assert Discovery.nodes(key) == []
    refute Discovery.registered?(key)
    refute Discovery.available?(key)
  end

  test "scope includes named workloads while group events match the exact key" do
    key = {:uploads, :storage}
    me = self()
    Discovery.register(:uploads)
    Discovery.register(key)
    {scope, snapshot} = Discovery.subscribe()
    assert %{:uploads => [^me], ^key => [^me]} = snapshot
    {group, [^me]} = Discovery.subscribe(:uploads)

    Discovery.unregister(key)
    assert_received {^scope, :leave, ^key, [^me]}
    refute_received {^group, _, ^key, _}

    providers = [start_provider(key), start_provider(key)]
    :pg.join(Discovery, :uploads, providers)
    :pg.leave(Discovery, :uploads, providers)

    for ref <- [scope, group], event <- [:join, :leave] do
      assert_received {^ref, ^event, :uploads, batch}
      assert Enum.sort(batch) == Enum.sort(providers)
    end
  end

  test "a concurrent join appears once across the snapshot and events" do
    provider = start_supervised!({Agent, fn -> :ok end})
    Agent.cast(provider, fn _ -> Discovery.register(:files) end)
    {ref, snapshot} = Discovery.subscribe(:files)
    Agent.update(provider, fn _ -> Discovery.unregister(:files) end)

    if snapshot == [] do
      assert_receive {^ref, :join, :files, [^provider]}
    else
      assert snapshot == [provider]
    end

    assert_receive {^ref, :leave, :files, [^provider]}
    refute_received {^ref, :join, :files, _}
  end

  test "unsubscribe flushes queued events and stops future events for only that reference" do
    me = self()
    {group, []} = Discovery.subscribe(:reports)
    {scope, _} = Discovery.subscribe()
    Discovery.register(:reports)
    Discovery.unregister(:reports)
    assert :ok = Discovery.unsubscribe(group)
    Discovery.register(:reports)

    assert_received {^scope, :join, :reports, [^me]}
    assert_received {^scope, :leave, :reports, [^me]}
    assert_received {^scope, :join, :reports, [^me]}
    refute_received {^group, _, _, _}
  end

  test "subscriber exit removes both monitors" do
    subscriber =
      start_supervised!({Agent, fn -> {Discovery.subscribe(), Discovery.subscribe(:files)} end})

    {{scope, _}, {group, _}} = Agent.get(subscriber, & &1)
    stop_supervised!(Agent)
    assert Discovery.unsubscribe(scope) == false
    assert Discovery.unsubscribe(group) == false
  end

  defp start_provider(key) do
    start_supervised!({Agent, fn -> Discovery.register(key) end},
      id: make_ref(),
      restart: :temporary
    )
  end
end
