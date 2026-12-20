defmodule GoodBase.Runtime.ProcessRefsTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.ProcessRefs

  @first %{runtime_id: "ri_00000000000000000000000000000001"}
  @second %{runtime_id: "ri_00000000000000000000000000000002"}
  @ctx %{identity: @first, profile: :dev_local, grants: MapSet.new(["inspection.v1"])}

  setup do
    identity = start_supervised!({Agent, fn -> @first end})
    opts = [name: nil, limit: 1, identity: fn -> {:ok, Agent.get(identity, & &1)} end]
    %{server: start_supervised!({ProcessRefs, opts}), identity: identity, opts: opts}
  end

  test "one monitor and stable handle across concurrent issuers, even at capacity", %{
    server: server
  } do
    pid = self()

    replies =
      1..16 |> Task.async_stream(fn _ -> ProcessRefs.identify(pid, server) end) |> Enum.uniq()

    assert [{:ok, {:ok, id}}] = replies
    assert Fields.id?(:process, id)
    assert {:monitors, [process: ^pid]} = Process.info(server, :monitors)
    assert {:error, :reference_limit} = ProcessRefs.identify(server, server)
    assert {:ok, ^pid} = ProcessRefs.resolve(@ctx, id, server)
  end

  test "DOWN frees capacity and replacement cannot inherit a handle", %{server: server} do
    target = start_supervised!({Task, fn -> Process.sleep(:infinity) end})
    {:ok, id} = ProcessRefs.identify(target, server)
    stop_supervised!(Task)
    assert {:ok, replacement} = ProcessRefs.identify(self(), server)
    refute replacement == id
    assert {:error, :process_gone} = ProcessRefs.resolve(@ctx, id, server)
    assert {:error, :process_gone} = ProcessRefs.identify(target, server)

    assert {:error, :process_gone} =
             ProcessRefs.resolve(@ctx, "pr_" <> String.duplicate("a", 32), server)
  end

  test "checks active identity and retires all handles on generation restart", context do
    %{server: server, identity: identity, opts: opts} = context
    {:ok, id} = ProcessRefs.identify(self(), server)
    Agent.update(identity, fn _ -> @second end)
    assert {:error, :stale_instance} = ProcessRefs.resolve(@ctx, id, server)
    stop_supervised!(ProcessRefs)
    assert {:error, :disabled} = ProcessRefs.resolve(@ctx, id, server)
    replacement = start_supervised!({ProcessRefs, opts})
    assert {:error, :stale_instance} = ProcessRefs.resolve(@ctx, id, replacement)

    assert {:error, :process_gone} =
             ProcessRefs.resolve(%{@ctx | identity: @second}, id, replacement)
  end

  test "loss of identity fails closed during generation teardown", %{server: server} do
    {:ok, id} = ProcessRefs.identify(self(), server)
    stop_supervised!(Agent)
    assert {:error, :disabled} = ProcessRefs.resolve(@ctx, id, server)
    assert {:error, :disabled} = ProcessRefs.identify(self(), server)
  end

  test "rejects ungranted, malformed and nonlocal lookups", %{server: server} do
    {:ok, id} = ProcessRefs.identify(self(), server)

    assert {:error, :access_denied} =
             ProcessRefs.resolve(%{@ctx | grants: MapSet.new()}, id, server)

    assert {:error, :access_denied} =
             ProcessRefs.resolve(%{@ctx | profile: :production}, id, server)

    assert {:error, :invalid_request} = ProcessRefs.resolve(@ctx, "<0.1.2>", server)
    assert {:error, :invalid_request} = ProcessRefs.identify("pid", server)

    remote =
      :erlang.binary_to_term(<<131, 88, 119, 14, "remote@fixture", 1::32, 0::32, 0::32>>, [:safe])

    assert node(remote) == :remote@fixture
    assert {:error, :invalid_request} = ProcessRefs.identify(remote, server)
    assert {:monitors, [process: _]} = Process.info(server, :monitors)
  end
end
