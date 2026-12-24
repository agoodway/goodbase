defmodule GoodBase.Issues.NetworkScannerTest do
  use ExUnit.Case, async: false

  alias GoodBase.Issues.NetworkScanner
  alias GoodBase.Issues.NetworkScanner.Config

  setup do
    original = Application.get_all_env(:goodbase_issues)

    on_exit(fn ->
      for {key, _val} <- Application.get_all_env(:goodbase_issues) do
        Application.delete_env(:goodbase_issues, key)
      end

      for {key, val} <- original do
        Application.put_env(:goodbase_issues, key, val)
      end
    end)

    :ok
  end

  describe "NetworkScanner.Config" do
    test "defaults to disabled and validates strategy, intervals, ports, and source" do
      Application.delete_env(:goodbase_issues, :network_scanner)
      cfg = Config.read()

      assert cfg.enabled == false
      assert cfg.host == "127.0.0.1"
      assert cfg.strategy == :deny
      assert cfg.scan_interval_ms == 3_600_000

      Application.put_env(:goodbase_issues, :network_scanner,
        enabled: true,
        scan_interval_ms: 1_000,
        connect_timeout_ms: 10,
        strategy: :bogus,
        severity: "nope",
        ports: [5432, 0, 70_000, "bad", 6379],
        source: String.duplicate("a", 100)
      )

      cfg2 = Config.read()
      assert cfg2.scan_interval_ms == 60_000
      assert cfg2.connect_timeout_ms == 100
      assert cfg2.strategy == :deny
      assert cfg2.severity == "warning"
      assert cfg2.ports == [5432, 6379]
      assert String.length(cfg2.source) == 64
      assert Config.scan_ports(cfg2) == [5432, 6379]
      assert Config.scan_ports(%{strategy: :allow, ports: [4000]}) == Config.well_known_ports()
    end
  end

  describe "NetworkScanner GenServer" do
    test "detects denied open TCP port, deduplicates, and resolves once closed" do
      test_pid = self()

      Req.Test.stub(GoodBase.Issues.NetScanStub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:netscan_req, conn.method, conn.request_path, body})

        case {conn.method, conn.request_path} do
          {"POST", "/api/v1/incidents"} ->
            Req.Test.json(conn, %{"data" => %{"id" => "net-inc-1"}})

          {"POST", "/api/v1/incidents/net-inc-1/resolve"} ->
            Req.Test.json(conn, %{"data" => %{"id" => "net-inc-1", "status" => "resolved"}})
        end
      end)

      Application.put_env(:goodbase_issues, :cloud_enabled, true)
      Application.put_env(:goodbase_issues, :async, false)
      Application.put_env(:goodbase_issues, :api_url, "https://goodissues.test")
      Application.put_env(:goodbase_issues, :api_key, "sk_test_123")
      Application.put_env(:goodbase_issues, :project_id, "proj-1")

      Application.put_env(:goodbase_issues, :req_options,
        plug: {Req.Test, GoodBase.Issues.NetScanStub}
      )

      {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, {:ip, {127, 0, 0, 1}}, reuseaddr: true])
      {:ok, port} = :inet.port(listen_socket)

      on_exit(fn -> :gen_tcp.close(listen_socket) end)

      scanner_config = %{
        enabled: true,
        scan_interval_ms: 60_000,
        host: "127.0.0.1",
        strategy: :deny,
        ports: [port],
        connect_timeout_ms: 500,
        severity: "warning",
        source: "network_scanner",
        reopen_window_hours: 24
      }

      pid =
        start_supervised!(
          {NetworkScanner,
           name: :test_network_scanner,
           scanner_config: scanner_config,
           hostname_fun: fn -> {:ok, ~c"app-01"} end}
        )

      assert :ok == GenServer.call(pid, :health)

      send(pid, :scan)
      assert :ok == GenServer.call(pid, :health)

      assert_receive {:netscan_req, "POST", "/api/v1/incidents", raw_body}
      decoded = Jason.decode!(raw_body)
      assert decoded["fingerprint"] == "network_scan_port_#{port}_app-01"
      assert decoded["context"]["port"] == port

      # Re-scan while still open does not re-create incident
      send(pid, :scan)
      assert :ok == GenServer.call(pid, :health)
      refute_receive {:netscan_req, "POST", "/api/v1/incidents", _}

      # Close listener and re-scan -> auto-resolves
      :ok = :gen_tcp.close(listen_socket)
      send(pid, :scan)
      assert :ok == GenServer.call(pid, :health)

      assert_receive {:netscan_req, "POST", "/api/v1/incidents/net-inc-1/resolve", _}

      # Subsequent scan after recovery does not re-resolve
      send(pid, :scan)
      assert :ok == GenServer.call(pid, :health)
      refute_receive {:netscan_req, "POST", "/api/v1/incidents/net-inc-1/resolve", _}
    end
  end
end
