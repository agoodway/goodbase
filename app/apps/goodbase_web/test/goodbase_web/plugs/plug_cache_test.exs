defmodule GoodBaseWeb.Plugs.PlugCacheTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias GoodBaseWeb.Plugs.BrowserPlugs
  alias GoodBaseWeb.Plugs.EndpointPlugs
  alias GoodBaseWeb.Plugs.PlugCache

  defmodule CountingPlug do
    @behaviour Plug

    @impl Plug
    def init(opts) do
      counter = Keyword.fetch!(opts, :counter)
      :atomics.add(counter, 1, 1)
      Keyword.get(opts, :return, {:initialized, Keyword.get(opts, :tag)})
    end

    @impl Plug
    def call(conn, initialized) do
      Plug.Conn.assign(conn, :counting_plug_opts, initialized)
    end
  end

  setup do
    PlugCache.clear()
    on_exit(fn -> PlugCache.clear() end)
    :ok
  end

  test "fetch_init/2 caches plug.init/1 results per {plug, opts}" do
    counter = :atomics.new(1, [])
    opts_a = [counter: counter, tag: :a]
    opts_b = [counter: counter, tag: :b]

    assert {:initialized, :a} = PlugCache.fetch_init(CountingPlug, opts_a)
    assert {:initialized, :a} = PlugCache.fetch_init(CountingPlug, opts_a)
    assert :atomics.get(counter, 1) == 1

    assert {:initialized, :b} = PlugCache.fetch_init(CountingPlug, opts_b)
    assert :atomics.get(counter, 1) == 2
  end

  test "fetch_init/2 caches nil and false return values" do
    counter = :atomics.new(1, [])

    assert nil == PlugCache.fetch_init(CountingPlug, counter: counter, return: nil)
    assert nil == PlugCache.fetch_init(CountingPlug, counter: counter, return: nil)
    assert :atomics.get(counter, 1) == 1

    assert false == PlugCache.fetch_init(CountingPlug, counter: counter, return: false)
    assert false == PlugCache.fetch_init(CountingPlug, counter: counter, return: false)
    assert :atomics.get(counter, 1) == 2
  end

  test "clear/0 erases only PlugCache entries" do
    counter = :atomics.new(1, [])
    opts = [counter: counter, tag: :reset]
    unrelated_key = {__MODULE__, :unrelated}

    :persistent_term.put(unrelated_key, :keep_me)
    on_exit(fn -> :persistent_term.erase(unrelated_key) end)

    assert {:initialized, :reset} = PlugCache.fetch_init(CountingPlug, opts)
    assert :atomics.get(counter, 1) == 1

    assert :ok = PlugCache.clear()
    assert :persistent_term.get(unrelated_key) == :keep_me

    assert {:initialized, :reset} = PlugCache.fetch_init(CountingPlug, opts)
    assert :atomics.get(counter, 1) == 2
  end

  test "EndpointPlugs initializes configured plugs once across requests" do
    original = Application.get_env(:goodbase_web, :pre_parser_plugs, [])
    counter = :atomics.new(1, [])

    Application.put_env(:goodbase_web, :pre_parser_plugs,
      counting: {CountingPlug, [counter: counter, tag: :endpoint]}
    )

    on_exit(fn -> Application.put_env(:goodbase_web, :pre_parser_plugs, original) end)

    conn1 = EndpointPlugs.call(conn(:get, "/"), [])
    conn2 = EndpointPlugs.call(conn(:get, "/"), [])

    assert conn1.assigns.counting_plug_opts == {:initialized, :endpoint}
    assert conn2.assigns.counting_plug_opts == {:initialized, :endpoint}
    assert :atomics.get(counter, 1) == 1
  end

  test "BrowserPlugs initializes configured plugs once across requests" do
    original = Application.get_env(:goodbase_web, :browser_plugs, [])
    counter = :atomics.new(1, [])

    Application.put_env(:goodbase_web, :browser_plugs,
      counting: {CountingPlug, [counter: counter, tag: :browser]}
    )

    on_exit(fn -> Application.put_env(:goodbase_web, :browser_plugs, original) end)

    conn1 = BrowserPlugs.call(conn(:get, "/"), [])
    conn2 = BrowserPlugs.call(conn(:get, "/"), [])

    assert conn1.assigns.counting_plug_opts == {:initialized, :browser}
    assert conn2.assigns.counting_plug_opts == {:initialized, :browser}
    assert :atomics.get(counter, 1) == 1
  end
end
