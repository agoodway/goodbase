defmodule GoodBaseWeb.ListenerWorkloadTest do
  use ExUnit.Case, async: false

  alias GoodBase.TestEnv
  alias GoodBase.Workloads
  alias GoodBaseWeb.Endpoint

  test "only a selected, configured listener serves HTTP while endpoint clients stay available" do
    on_exit(fn -> :ok = Application.start(:goodbase_web) end)
    :ok = Application.stop(:goodbase_web)

    selected = Application.fetch_env!(:goodbase, :selected_workloads)
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, selected)
    TestEnv.put_env_on_exit(:goodbase, :workload_selector, "goodbase_web")

    TestEnv.put_env_on_exit(
      :goodbase_web,
      Endpoint,
      Application.fetch_env!(:goodbase_web, Endpoint)
    )

    on_exit(fn -> Application.stop(:goodbase_web) end)

    boot("goodbase_web", true, 0)
    assert {:ok, {ip, port}} = Endpoint.server_info(:http)
    assert %{status: 200} = Req.get!("http://127.0.0.1:#{port}/robots.txt", retry: false)

    :ok = Application.stop(:goodbase_web)
    boot("none", true, port)
    assert {:error, :econnrefused} = :gen_tcp.connect(ip, port, [], 1_000)
    assert Endpoint.url() == "https://web.example.org"
    :ok = Endpoint.subscribe("listener-test")
    :ok = Endpoint.broadcast("listener-test", "ping", %{})
    assert_receive %Phoenix.Socket.Broadcast{topic: "listener-test", event: "ping"}

    :ok = Application.stop(:goodbase_web)
    boot("goodbase_web", false, port)
    assert {:error, :econnrefused} = :gen_tcp.connect(ip, port, [], 1_000)
  end

  defp boot(selector, server, port) do
    Application.put_env(:goodbase, :workload_selector, selector)
    Workloads.configure!()

    TestEnv.merge_keyword_env(:goodbase_web, Endpoint,
      server: server,
      http: [ip: {127, 0, 0, 1}, port: port],
      url: [scheme: "https", host: "web.example.org", port: 443]
    )

    :ok = Application.start(:goodbase_web)
  end
end
