defmodule GoodBase.WorkloadsTest do
  use ExUnit.Case, async: false

  @behaviour GoodBase.Workloads.Source

  alias GoodBase.TestEnv
  alias GoodBase.Workloads

  @impl true
  def workloads, do: [:media, {:media, :audio}, {:media, :video}]

  setup do
    TestEnv.put_env_on_exit(:goodbase, :active_apps, [:media, :pools])
    TestEnv.put_env_on_exit(:goodbase, :extra_workloads, media: __MODULE__, pools: UserApp.Pools)
    TestEnv.put_env_on_exit(:goodbase, :workload_selector, nil)
    selected = Application.fetch_env!(:goodbase, :selected_workloads)
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, selected)
  end

  test "changing the environment after boot leaves selection unchanged" do
    original = System.get_env("GOODBASE_WORKLOADS")

    on_exit(fn ->
      if original,
        do: System.put_env("GOODBASE_WORKLOADS", original),
        else: System.delete_env("GOODBASE_WORKLOADS")
    end)

    configure("media:audio")
    System.put_env("GOODBASE_WORKLOADS", "none")
    Application.put_env(:goodbase, :workload_selector, "all")
    assert Workloads.enabled?(:media, :audio)
    refute Workloads.enabled?(:media, :video)
  end

  test "unset and all select only declared keys" do
    for selector <- [nil, " all ", "all,all"] do
      configure(selector)
      assert Workloads.enabled?(:media)
      assert Workloads.enabled?(:media, :audio)
      assert Workloads.enabled?(:pools, :large)
      refute Workloads.enabled?(:pools)
      refute Workloads.enabled?(:media, :missing)
    end
  end

  test "none omits both kinds of conditional children" do
    configure("none")
    assert Workloads.children(:media, [Task.Supervisor]) == []
    assert Workloads.children(:media, :video, [Task.Supervisor]) == []
  end

  test "app selection includes every name and preserves the configured children" do
    configure("media")
    refute Workloads.available?(:media)
    refute Workloads.available?(:media, :video)
    specs = [{Task.Supervisor, name: MediaTasks}, Registry]
    assert Workloads.children(:media, specs) == specs
    assert Workloads.children(:media, :video, specs) == specs
    assert Workloads.enabled?(:media, :audio)
    refute Workloads.enabled?(:pools, :small)
  end

  test "none still discovers explicit providers and keeps app and named events separate" do
    configure("none")
    me = self()
    {app, []} = Workloads.subscribe(:media)
    {audio, []} = Workloads.subscribe(:media, :audio)
    :ok = Workloads.register(:media, :audio)
    assert_received {^audio, :join, {:media, :audio}, [^me]}
    refute_received {^app, _, _, _}
    refute Workloads.registered?(:media)
    assert Workloads.registered?(:media, :audio)
    assert Workloads.available?(:media, :audio)
    assert Workloads.members(:media, :audio) == [me]
    assert Workloads.nodes(:media, :audio) == [node()]
    refute Workloads.enabled?(:media, :audio)

    :ok = Workloads.register(:media)
    assert_received {^app, :join, :media, [^me]}
    {scope, snapshot} = Workloads.subscribe()
    assert %{:media => [^me], {:media, :audio} => [^me]} = snapshot
    :ok = Workloads.unregister(:media, :audio)
    assert_received {^scope, :leave, {:media, :audio}, [^me]}
    refute Workloads.available?(:media, :audio)
    assert Workloads.members(:media) == [me]
    assert Workloads.nodes(:media) == [node()]
    :ok = Workloads.unsubscribe(scope)
    :ok = Workloads.unregister(:media)
    refute Workloads.available?(:media)
  end

  test "mixed selectors expand a named-only app without broadening a named selector" do
    configure(" media:video, pools , media:video, pools:small ")
    assert Workloads.enabled?(:pools, :small)
    assert Workloads.enabled?(:pools, :large)
    assert Workloads.enabled?(:media, :video)
    refute Workloads.enabled?(:media, :audio)
    refute Workloads.enabled?(:media)
  end

  test "rejects empty tokens, mixed sentinels and undeclared keys with the original value" do
    unknown = "unknown_#{System.unique_integer([:positive])}"

    for value <- [
          "",
          "  ",
          "media,",
          "media,,pools",
          "all,media",
          "media,none",
          "none,all",
          "media:vido",
          unknown
        ] do
      error = assert_raise ArgumentError, fn -> configure(value) end
      assert error.message =~ "GOODBASE_WORKLOADS=#{inspect(value)}"
    end

    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end
  end

  defp configure(selector) do
    Application.put_env(:goodbase, :workload_selector, selector)
    Workloads.configure!()
  end
end
