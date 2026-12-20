defmodule GoodBase.Runtime.Observation.ViewsTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.Observation.Views
  alias GoodBase.Runtime.Observation.Views.Head
  alias Phoenix.HTML.Safe
  alias Phoenix.LiveView.Socket

  @tag_value "_v8AESIzRFVmd4iZqrvM3Q"
  @other Base.url_encode64(<<1::128>>, padding: false)
  @view "GoodBaseWeb.AccountSettingsLive"
  @id "lv_00000000000000000000000000000001"
  @second "lv_00000000000000000000000000000002"
  @ref "pr_85a67376ab03403a9b9a91ef115f2484"
  @ctx %{runtime_id: "runtime", epoch: "epoch", principal: "local", deadline_us: 1_000_000_000}
  @opts %{view: @view, event: "save", ttl_ms: 1000, grace_ms: 0, retry_digest: nil}
  @labels %{
    {"lv.event", "view"} => MapSet.new([@view]),
    {"lv.event", "event", @view} => MapSet.new(["save", "validate"])
  }

  defp recorder(extra \\ []) do
    clock = :atomics.new(1, [])
    owner = self()

    opts = [
      enabled: true,
      name: nil,
      runtime_id: @ctx.runtime_id,
      epoch: @ctx.epoch,
      origin_native: System.monotonic_time(),
      now: fn -> :atomics.get(clock, 1) end,
      labels: @labels,
      open: fn _, request ->
        send(owner, {:open, request})
        {:ok, %{cut: %{observation_id: "obs_1", selector: request.selector, state: :open}}}
      end,
      get: fn _, id -> {:ok, %{cut: %{observation_id: id, state: :sealed}}} end
    ]

    server = start_supervised!({Views, Keyword.merge(opts, extra)})
    handle = Views.handle(server)
    {handle, Views.callbacks(handle), clock}
  end

  defp socket(tag) do
    %Socket{
      transport_pid: self(),
      private: %{
        connect_params: %{"_gb_tab" => tag, "_mounts" => 0, "_csrf_token" => "csrf-canary"}
      }
    }
  end

  defp mount(hooks, tag \\ @tag_value, id \\ @id, pid \\ self()) do
    digest = hooks.mount_start.(socket(tag))
    hooks.mount_stop.(digest, id, @view, pid)
  end

  defp marker do
    %{__changed__: nil}
    |> Head.root_head()
    |> Safe.to_iodata()
    |> IO.iodata_to_binary()
    |> String.trim()
  end

  test "the head slot opts in only during explicitly enabled generation lifetime" do
    assert :ignore = Views.start_link([])
    assert :ignore = Views.start_link(enabled: false)
    assert marker() == ""
    recorder(name: Views)
    assert marker() =~ ~s(name="gb-tab-tag" content="gb.runtime.tab")
    stop_supervised!(Views)
    assert marker() == ""
  end

  test "only first connected root joins supply a digest and only success publishes it" do
    {handle, hooks, _} = recorder()
    socket = socket(@tag_value)

    for invalid <- [
          %{socket | parent_pid: self()},
          %{socket | transport_pid: nil},
          %{socket | private: %{}},
          put_in(socket.private.connect_params["_mounts"], 1),
          socket("invalid"),
          nil
        ] do
      assert is_nil(hooks.mount_start.(invalid))
    end

    assert <<_::256>> = digest = hooks.mount_start.(socket)
    assert {:error, :target_not_found} = Views.arm(handle, @ctx, @tag_value, @opts)
    assert :error = hooks.mount_stop.(digest, @id, "unapproved", self())
    assert :error = hooks.mount_stop.(digest, "bogus", @view, self())
    assert :ok = hooks.mount_stop.(digest, @id, @view, self())

    assert {:error, :unsupported_selector} =
             Views.arm(handle, @ctx, @tag_value, %{@opts | event: "other"})

    assert {:ok, _} = Views.arm(handle, @ctx, @tag_value, @opts)
    assert_receive {:open, %{selector: %{view_id: @id, view: @view, event: "save"}} = open}

    for value <- [open, :sys.get_state(handle.owner), :ets.tab2list(handle.bindings)] do
      bytes = :erlang.term_to_binary(value)
      refute bytes =~ @tag_value
      refute bytes =~ "csrf-canary"
    end
  end

  test "mounts remain bounded with the owner suspended and stale callbacks fail closed" do
    {handle, hooks, _} = recorder()
    :sys.suspend(handle.owner)

    try do
      for _ <- 1..256, do: assert(:ok = mount(hooks))
      assert :error = mount(hooks)
      assert %{staged: 256, rejected: 1} = Views.status(handle)
      assert {:message_queue_len, count} = Process.info(handle.owner, :message_queue_len)
      assert count <= 2
    after
      :sys.resume(handle.owner)
    end

    stop_supervised!(Views)
    assert :error = mount(hooks)
    assert {:error, :recorder_restarted} = Views.arm(handle, @ctx, @tag_value, @opts)
    refute Views.live?(handle, @ctx.epoch, @id)
  end

  test "a duplicate marker fails closed even if one candidate disconnects" do
    {handle, hooks, _} = recorder()
    pid = start_supervised!({Task, fn -> Process.sleep(:infinity) end})
    assert :ok = mount(hooks)
    assert :ok = mount(hooks, @tag_value, @second, pid)
    assert {:error, :target_ambiguous} = Views.arm(handle, @ctx, @tag_value, @opts)
    stop_supervised!(Task)
    assert {:error, :target_ambiguous} = Views.arm(handle, @ctx, @tag_value, @opts)
    refute Views.live?(handle, @ctx.epoch, @id)
    refute_received {:open, _}
  end

  test "a successful arm is exclusive and keyed retries survive disconnect without rearming" do
    owner = self()
    {handle, hooks, _} = recorder(target_lost: fn id -> send(owner, {:lost, id}) end)
    pid = start_supervised!({Task, fn -> Process.sleep(:infinity) end})
    keyed = %{@opts | retry_digest: <<1::256>>}
    :ok = mount(hooks, @tag_value, @id, pid)
    assert {:ok, %{cut: %{observation_id: "obs_1"}}} = Views.arm(handle, @ctx, @tag_value, keyed)
    assert_receive {:open, _}
    assert {:error, :target_busy} = Views.arm(handle, @ctx, @tag_value, @opts)
    assert {:error, :key_conflict} = Views.arm(handle, @ctx, @other, keyed)
    assert {:error, :key_conflict} = Views.arm(handle, @ctx, @tag_value, %{keyed | ttl_ms: 2000})
    stop_supervised!(Task)
    assert_receive {:lost, @id}
    :ok = mount(hooks, @tag_value, @second)

    assert {:ok, %{cut: %{observation_id: "obs_1", state: :sealed}}} =
             Views.arm(handle, @ctx, @tag_value, keyed)

    assert {:error, reason} = Views.arm(handle, @ctx, @tag_value, @opts)
    assert reason in [:target_lost, :target_busy]
    refute Views.live?(handle, @ctx.epoch, @second)
    refute_received {:open, _}
  end

  test "an explicit rejection releases the reservation and concurrent callers cannot steal it" do
    owner = self()

    open = fn _, _ ->
      send(owner, {:reserved, self()})

      receive do
        {:result, result} -> result
      end
    end

    {handle, hooks, _} = recorder(open: open)
    :ok = mount(hooks)
    arm = fn -> Views.arm(handle, @ctx, @tag_value, @opts) end
    first = Task.async(arm)
    assert_receive {:reserved, server}
    second = Task.async(arm)
    assert Views.live?(handle, @ctx.epoch, @id)
    send(server, {:result, {:error, :capacity}})
    assert Task.await(first) == {:error, :capacity}
    assert_receive {:reserved, ^server}
    third = Task.async(arm)
    send(server, {:result, {:ok, %{cut: %{observation_id: "obs_2"}}}})
    assert {:ok, _} = Task.await(second)
    assert {:error, :target_busy} = Task.await(third)
    refute_received {:reserved, _}
  end

  test "capacity never steals a live binding and the deadline frees its slot" do
    {handle, hooks, clock} = recorder(capacity: 1)
    pid = start_supervised!({Task, fn -> Process.sleep(:infinity) end})
    :ok = mount(hooks)
    :ok = mount(hooks, @other, @second, pid)
    assert {:error, :target_not_found} = Views.arm(handle, @ctx, @other, @opts)
    assert {:ok, _} = Views.arm(handle, @ctx, @tag_value, @opts)
    assert %{bindings: 1, rejected: 1} = Views.status(handle)
    :atomics.put(clock, 1, 300_000_000)
    refute Views.live?(handle, @ctx.epoch, @id)
    assert {:error, :target_not_found} = Views.arm(handle, @ctx, @tag_value, @opts)
    :ok = mount(hooks, @other, @second, pid)

    assert {:ok, %{cut: %{selector: %{view_id: @second}}}} =
             Views.arm(handle, @ctx, @other, @opts)
  end

  test "remount and epoch changes invalidate the old process handoff" do
    {handle, hooks, _} = recorder()
    :ok = mount(hooks)
    assert {:ok, _} = Views.arm(handle, @ctx, @tag_value, @opts)
    owner = self()
    issue = fn ^owner -> {:ok, @ref} end
    assert {:ok, @ref} = Views.process_id(handle, @ctx, @id, issue)

    assert {:error, :recorder_restarted} =
             Views.process_id(handle, %{@ctx | epoch: "new"}, @id, issue)

    assert {:error, :timeout} = Views.arm(handle, %{@ctx | deadline_us: 0}, @tag_value, @opts)
    :ok = mount(hooks, @other, @second)
    assert {:ok, _} = Views.arm(handle, @ctx, @other, @opts)
    assert {:error, :target_lost} = Views.process_id(handle, @ctx, @id, issue)
    assert {:error, :target_lost} = Views.process_id(handle, @ctx, @second, &{:ok, &1})
  end

  test "a process dying during P1 issuance cannot yield a stale handle" do
    {handle, hooks, _} = recorder()
    pid = start_supervised!({Task, fn -> Process.sleep(:infinity) end})
    :ok = mount(hooks, @tag_value, @id, pid)
    assert {:ok, _} = Views.arm(handle, @ctx, @tag_value, @opts)

    issue = fn ^pid ->
      stop_supervised!(Task)
      {:ok, @ref}
    end

    assert {:error, :target_lost} = Views.process_id(handle, @ctx, @id, issue)
  end

  test "writer contention leaves the one-shot binding available for retry" do
    open = fn _, _ ->
      case Process.put(:attempted, true) do
        nil -> {:error, :busy}
        true -> {:ok, %{cut: %{observation_id: "obs_1"}}}
      end
    end

    {handle, hooks, _} = recorder(open: open)
    :ok = mount(hooks)
    assert {:error, :busy} = Views.arm(handle, @ctx, @tag_value, @opts)
    assert {:ok, _} = Views.arm(handle, @ctx, @tag_value, @opts)
    assert {:error, :target_busy} = Views.arm(handle, @ctx, @tag_value, @opts)
  end

  test "a failed reply permits only the same principal and normalized retry to resolve the arm" do
    calls = :atomics.new(1, [])

    open = fn _, _ ->
      case :atomics.add_get(calls, 1, 1) do
        1 -> exit(:timeout)
        2 -> {:ok, %{cut: %{observation_id: "obs_1"}}}
      end
    end

    {handle, hooks, _} = recorder(open: open)
    :ok = mount(hooks)
    keyed = %{@opts | retry_digest: <<1::256>>}
    assert {:error, :unavailable} = Views.arm(handle, @ctx, @tag_value, keyed)
    assert {:error, :target_busy} = Views.arm(handle, @ctx, @tag_value, @opts)

    assert {:error, :target_busy} =
             Views.arm(handle, %{@ctx | principal: "peer"}, @tag_value, keyed)

    assert {:error, :key_conflict} =
             Views.arm(handle, @ctx, @tag_value, %{keyed | event: "validate"})

    assert {:ok, %{cut: %{observation_id: "obs_1"}}} = Views.arm(handle, @ctx, @tag_value, keyed)

    assert {:ok, %{cut: %{state: :sealed, observation_id: "obs_1"}}} =
             Views.arm(handle, @ctx, @tag_value, keyed)
  end
end
