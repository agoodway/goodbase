defmodule GoodBase.Issues.CloudIPBlockerTest do
  use GoodBaseWeb.ConnCase, async: false

  alias GoodBase.Issues.CloudIPBlocker
  alias GoodBase.Issues.CloudIPBlocker.{Config, Distributor, Fetcher, Store}
  alias GoodBase.IssuesWeb.Plugs.CloudIPBlocker, as: CloudIPBlockerPlug

  setup do
    original_issues = Application.get_all_env(:goodbase_issues)
    original_client_ip = Application.get_env(:goodbase_web, GoodBaseWeb.ClientIP)
    Store.clear()

    on_exit(fn ->
      Store.clear()

      for {key, _val} <- Application.get_all_env(:goodbase_issues) do
        Application.delete_env(:goodbase_issues, key)
      end

      for {key, val} <- original_issues do
        Application.put_env(:goodbase_issues, key, val)
      end

      if is_nil(original_client_ip) do
        Application.delete_env(:goodbase_web, GoodBaseWeb.ClientIP)
      else
        Application.put_env(:goodbase_web, GoodBaseWeb.ClientIP, original_client_ip)
      end
    end)

    :ok
  end

  describe "CloudIPBlocker.Config" do
    test "defaults to disabled and enforces interval floors" do
      Application.delete_env(:goodbase_issues, :cloud_ip_blocker)
      cfg = Config.read()
      assert cfg.enabled == false
      assert cfg.fetch_interval_ms == 21_600_000

      Application.put_env(:goodbase_issues, :cloud_ip_blocker,
        enabled: true,
        fetch_interval_ms: 100,
        retry_base_ms: 10,
        retry_max_ms: 100
      )

      cfg2 = Config.read()
      assert cfg2.enabled == true
      assert cfg2.fetch_interval_ms == 60_000
      assert cfg2.retry_base_ms == 1_000
      assert cfg2.retry_max_ms == 60_000
    end
  end

  describe "CloudIPBlocker.Store" do
    test "matches IPv4 and IPv6 CIDRs, ignores invalid CIDRs, and returns nil when empty" do
      assert Store.lookup({54, 1, 2, 3}) == nil

      Store.build_and_put(["54.0.0.0/8", "2600:1f18::/32", "not-a-cidr", nil])

      assert Store.lookup({54, 210, 5, 1}) == true
      assert Store.lookup({198, 51, 100, 10}) == false
      assert Store.lookup({0x2600, 0x1F18, 0, 0, 0, 0, 0, 1}) == true
      assert Store.lookup({0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}) == false

      Store.clear()
      assert Store.lookup({54, 210, 5, 1}) == nil
    end
  end

  describe "CloudIPBlocker.Fetcher and coordinator" do
    test "fetches snapshot-pinned pages and populates persistent_term store" do
      Req.Test.stub(GoodBase.Issues.CloudIPStub, fn conn ->
        case conn.request_path do
          "/api/v1/cloud-ip-ranges/sync-state" ->
            Req.Test.json(conn, %{"data" => %{"id" => "snap-99"}})

          "/api/v1/cloud-ip-ranges" ->
            conn = Plug.Conn.fetch_query_params(conn)
            assert conn.query_params["snapshot_id"] == "snap-99"

            case conn.query_params["page"] do
              "1" ->
                Req.Test.json(conn, %{
                  "data" => [%{"cidr" => "3.0.0.0/8"}],
                  "meta" => %{"page" => 1, "total_pages" => 2}
                })

              "2" ->
                Req.Test.json(conn, %{
                  "data" => [%{"cidr" => "52.0.0.0/8"}],
                  "meta" => %{"page" => 2, "total_pages" => 2}
                })
            end
        end
      end)

      Application.put_env(:goodbase_issues, :cloud_enabled, true)
      Application.put_env(:goodbase_issues, :api_url, "https://goodissues.test")
      Application.put_env(:goodbase_issues, :api_key, "sk_test_123")
      Application.put_env(:goodbase_issues, :project_id, "proj-1")

      Application.put_env(:goodbase_issues, :req_options,
        plug: {Req.Test, GoodBase.Issues.CloudIPStub}
      )

      {:ok, %{client: client}} = GoodBase.Issues.Config.cloud_config()

      assert {:ok, %{snapshot_id: "snap-99", cidr_blocks: ["3.0.0.0/8", "52.0.0.0/8"]}} =
               Fetcher.fetch(client)

      assert {0, []} == Distributor.broadcast(Iptrie.new())

      pid = start_supervised!({CloudIPBlocker, enabled: true, fetch_interval_ms: 600_000})
      # Sync with GenServer so initial :fetch completes
      assert {:ok, status} = CloudIPBlocker.status()
      assert status.role == :leader
      assert status.snapshot_id == "snap-99"
      assert status.range_count == 2
      assert Store.lookup({3, 1, 2, 3}) == true
      assert Store.lookup({52, 10, 20, 30}) == true
      assert Store.lookup({198, 51, 100, 1}) == false

      assert {:ok, %{snapshot_id: "snap-99", range_count: 2}} = CloudIPBlocker.fetch_now()
      _ = :sys.get_state(pid)
    end

    test "Distributor handles timed-out node pushes without crashing the caller" do
      trie = Iptrie.new([{"3.0.0.0/8", true}])

      push_fun = fn
        :fast@host, _trie ->
          {:ok, :fast@host}

        :slow@host, _trie ->
          receive do
            :never -> :ok
          end
      end

      assert {1, [:slow@host]} ==
               Distributor.broadcast(trie,
                 nodes: [:fast@host, :slow@host],
                 timeout: 50,
                 push_fun: push_fun
               )
    end

    test "leader pushes current trie on :nodeup and standby :sync_node" do
      test_pid = self()

      Req.Test.stub(GoodBase.Issues.CloudIPSyncStub, fn conn ->
        case conn.request_path do
          "/api/v1/cloud-ip-ranges/sync-state" ->
            Req.Test.json(conn, %{"data" => %{"id" => "snap-sync"}})

          "/api/v1/cloud-ip-ranges" ->
            Req.Test.json(conn, %{
              "data" => [%{"cidr" => "54.0.0.0/8"}],
              "meta" => %{"page" => 1, "total_pages" => 1}
            })
        end
      end)

      Application.put_env(:goodbase_issues, :cloud_enabled, true)
      Application.put_env(:goodbase_issues, :api_url, "https://goodissues.test")
      Application.put_env(:goodbase_issues, :api_key, "sk_test_123")
      Application.put_env(:goodbase_issues, :project_id, "proj-1")

      Application.put_env(:goodbase_issues, :req_options,
        plug: {Req.Test, GoodBase.Issues.CloudIPSyncStub}
      )

      push_fun = fn target_node, trie ->
        send(test_pid, {:trie_pushed, target_node, Iptrie.lookup(trie, {54, 1, 2, 3}) != nil})
        {:ok, target_node}
      end

      pid =
        start_supervised!(
          {CloudIPBlocker, enabled: true, fetch_interval_ms: 600_000, push_fun: push_fun}
        )

      assert {:ok, %{role: :leader, snapshot_id: "snap-sync"}} = CloudIPBlocker.status()

      send(pid, {:nodeup, :peer_a@host})
      assert_receive {:trie_pushed, :peer_a@host, true}, 1_000

      GenServer.cast(pid, {:sync_node, :peer_b@host})
      assert_receive {:trie_pushed, :peer_b@host, true}, 1_000

      # Ignoring :nodedown keeps leader healthy.
      send(pid, {:nodedown, :peer_a@host})
      assert {:ok, %{role: :leader}} = CloudIPBlocker.status()
    end
  end

  describe "GoodBase.IssuesWeb.Plugs.CloudIPBlocker" do
    test "blocks cloud IPs, allows non-cloud IPs, and respects :on_missing_cloud_ips", %{
      conn: conn
    } do
      assert_raise ArgumentError, fn ->
        CloudIPBlockerPlug.init(on_missing_cloud_ips: :invalid)
      end

      # Missing trie defaults to :block
      blocked_default =
        %{conn | remote_ip: {198, 51, 100, 5}}
        |> CloudIPBlockerPlug.call(CloudIPBlockerPlug.init([]))

      assert blocked_default.halted
      assert blocked_default.status == 403

      # Missing trie with :allow passes through
      allowed_missing =
        %{build_conn() | remote_ip: {198, 51, 100, 5}}
        |> CloudIPBlockerPlug.call(CloudIPBlockerPlug.init(on_missing_cloud_ips: :allow))

      refute allowed_missing.halted

      Store.build_and_put(["54.0.0.0/8"])

      # Direct cloud IP blocked with custom status/body
      opts = CloudIPBlockerPlug.init(blocked_status: 451, blocked_body: "Cloud blocked")

      blocked =
        %{build_conn() | remote_ip: {54, 1, 2, 3}}
        |> CloudIPBlockerPlug.call(opts)

      assert blocked.halted
      assert blocked.status == 451
      assert blocked.resp_body == "Cloud blocked"

      # Residential IP passes through
      allowed =
        %{build_conn() | remote_ip: {198, 51, 100, 5}}
        |> CloudIPBlockerPlug.call(CloudIPBlockerPlug.init([]))

      refute allowed.halted
    end

    test "resolves client IP via GoodBaseWeb.ClientIP trusted proxy headers" do
      Store.build_and_put(["54.0.0.0/8"])

      Application.put_env(:goodbase_web, GoodBaseWeb.ClientIP,
        headers: ["x-forwarded-for"],
        trusted_proxies: ["10.0.0.0/8"]
      )

      # Trusted proxy forwarding a cloud IP -> blocked
      proxied_cloud =
        %{build_conn() | remote_ip: {10, 0, 0, 1}}
        |> put_req_header("x-forwarded-for", "54.20.30.40, 10.0.0.2")
        |> CloudIPBlockerPlug.call(CloudIPBlockerPlug.init([]))

      assert proxied_cloud.halted
      assert proxied_cloud.status == 403

      # Untrusted peer spoofing a residential header while actually on a cloud IP -> still blocked
      spoofed =
        %{build_conn() | remote_ip: {54, 20, 30, 40}}
        |> put_req_header("x-forwarded-for", "198.51.100.5")
        |> CloudIPBlockerPlug.call(CloudIPBlockerPlug.init([]))

      assert spoofed.halted
      assert spoofed.status == 403
    end
  end
end
