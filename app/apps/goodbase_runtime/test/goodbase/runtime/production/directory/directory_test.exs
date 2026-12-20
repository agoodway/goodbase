defmodule GoodBase.Runtime.Production.DirectoryTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Production.{Directory, Policy, TenantGrant}

  setup do
    {s, []} = Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)
    {:ok, policy} = Policy.parse(s.policy)
    [principal, other] = s.principals
    [first, second] = s.observations
    table = :ets.new(:directory, [:public])
    :ets.insert(table, now: s.now, principal: principal, pin: Policy.pin(policy))
    owner = self()

    local = %Directory{
      runtime_id: first.runtime_id,
      release_id: "release-1",
      policy: policy,
      active: fn -> :ets.lookup_element(table, :pin, 2) end,
      clock: fn -> :ets.lookup_element(table, :now, 2) end,
      principal: fn _ -> {:ok, :ets.lookup_element(table, :principal, 2)} end,
      store: store(table),
      read: fn grant, request ->
        send(owner, {:read, grant.binding.runtime_id, request})
        {:ok, envelope(grant.binding, request)}
      end
    }

    transport = %{
      mode: :authenticated_encrypted,
      key: :crypto.strong_rand_bytes(32),
      reachable?: &(&1 == second.runtime_id),
      claim: fn boot, nonce, expiry ->
        if :ets.insert_new(table, {{:nonce, boot, nonce}, expiry}), do: :ok, else: :error
      end,
      send: fn _, _ -> flunk("target may never forward") end
    }

    remote = %{
      local
      | runtime_id: second.runtime_id,
        release_id: "release-2",
        transport: transport
    }

    ingress = %{
      local
      | transport: %{
          transport
          | send: fn boot, packet ->
              send(owner, {:sent, boot, packet})
              Directory.accept(remote, packet)
            end
        }
    }

    for node <- [local, remote], do: :ok = Directory.heartbeat(node, principal.account_id)

    binding =
      TenantGrant.bind(
        %{
          deployment: first.deployment,
          operation: :observations,
          runtime_id: remote.runtime_id,
          reason: :investigation
        },
        principal
      )

    [
      table: table,
      local: local,
      remote: remote,
      ingress: ingress,
      now: s.now,
      principal: principal,
      other: other,
      request_id: s.pre_auth.request_id,
      observation: first.id,
      list: grant(local, binding),
      here: grant(local, %{binding | runtime_id: local.runtime_id}),
      nodes: grant(local, %{binding | operation: :nodes, runtime_id: nil})
    ]
  end

  defp grant(directory, binding) do
    {:ok, principal} = directory.principal.(binding)

    {:ok, grant} =
      TenantGrant.read(
        directory.policy,
        directory.active.(),
        binding,
        principal,
        directory.clock.()
      )

    grant
  end

  defp store(table) do
    %{
      register: fn row ->
        true = :ets.insert(table, {{:row, row.account_id, row.runtime_id}, row})
        :ok
      end,
      fetch: fn scope, id ->
        case :ets.lookup(table, {:row, scope.account_id, id}) do
          [{_, row}] -> {:ok, row}
          [] -> :not_found
        end
      end,
      list: fn scope, target, limit ->
        rows =
          for {{:row, account, id}, row} <- :ets.tab2list(table),
              account == scope.account_id,
              target in [nil, id],
              do: row

        {:ok, rows |> Enum.sort_by(& &1.runtime_id) |> Enum.take(limit)}
      end
    }
  end

  defp envelope(reader, request) do
    %{
      "version" => 1,
      "operation" => Atom.to_string(reader.operation),
      "profile" => "production",
      "worktree_id" => nil,
      "runtime_id" => reader.runtime_id,
      "deployment" => reader.deployment,
      "schema" => "runtime.production.v1",
      "request_id" => request.request_id,
      "coverage" => %{"scope" => "production_node"},
      "redaction" => "prod-v1",
      "status" => "complete",
      "ok" => true,
      "error" => nil,
      "data" => %{"observation_id" => request.params["id"]}
    }
  end

  defp replace_row(c, changes) do
    {:ok, row} = c.local.store.fetch.(c.list.binding, c.remote.runtime_id)
    :ok = c.local.store.register.(Map.merge(row, changes))
  end

  defp via(c, callback), do: %{c.ingress | transport: %{c.ingress.transport | send: callback}}

  test "registers bounded tenant rows and publishes only opaque identity, release and last seen",
       c do
    assert Directory.heartbeat_ms() == 5_000
    assert {:error, :forbidden} = Directory.heartbeat(c.local, "*")
    assert {:ok, row} = c.local.store.fetch.(c.list.binding, c.remote.runtime_id)
    assert DateTime.diff(row.expires_at, c.now, :microsecond) == 15_000_000
    assert row.policy == c.list.policy
    assert row.account_id == c.principal.account_id
    replace_row(c, %{hostname: "SECRET", route: "SECRET"})
    assert {:ok, %{partial: false, nodes: nodes}} = Directory.discover(c.ingress, c.nodes)
    assert Enum.map(nodes, & &1["runtime_id"]) == [c.remote.runtime_id, c.local.runtime_id]
    assert Enum.all?(nodes, &(Map.keys(&1) |> Enum.sort() == ~w(last_seen release_id runtime_id)))

    assert {:ok, %{partial: true, truncated: true, nodes: [_]}} =
             Directory.discover(c.ingress, c.nodes, 1)

    assert {:error, :invalid_request} = Directory.discover(c.local, c.nodes, 26)
    :ets.insert(c.table, {:pin, %{c.list.policy | enabled: false}})
    assert {:error, :forbidden} = Directory.heartbeat(c.local, c.principal.account_id)
    assert {:error, :forbidden} = Directory.discover(c.local, c.nodes)
  end

  test "unencrypted or absent transport only advertises and serves the explicit local boot", c do
    for transport <- [
          nil,
          %{c.ingress.transport | mode: :plain},
          %{c.ingress.transport | key: nil}
        ] do
      node = %{c.local | transport: transport}
      assert {:ok, %{partial: true, nodes: [row]}} = Directory.discover(node, c.nodes)
      assert row["runtime_id"] == c.local.runtime_id
      assert {:error, :node_unavailable} = Directory.route(node, c.list, c.request_id, %{})
      assert {:ok, _} = Directory.route(node, c.here, c.request_id, %{})
      assert_received {:read, _, _}
    end

    refute_received {:sent, _, _}
  end

  test "rejects implicit, arbitrary and non-history targets and malformed filters", c do
    for target <- [nil, "*", "node@host", "ri_1"] do
      bad = put_in(c.here, [:binding, :runtime_id], target)
      assert {:error, :invalid_request} = Directory.route(c.local, bad, c.request_id, %{})
    end

    for op <- [:incident, :nodes, :trace] do
      assert {:error, :invalid_request} =
               Directory.route(
                 c.local,
                 put_in(c.here, [:binding, :operation], op),
                 c.request_id,
                 %{}
               )
    end

    for args <- [
          %{"limit" => 26},
          %{"host" => "alias"},
          %{"action" => "*"},
          %{"cursor" => "bad token"}
        ] do
      assert {:error, :invalid_request} = Directory.route(c.local, c.here, c.request_id, args)
    end

    refute_received {:read, _, _}
  end

  test "expiry is exclusive and a refresh is scoped to the same boot", c do
    :ets.insert(c.table, {:now, DateTime.add(c.now, 14_999, :millisecond)})
    assert {:ok, _} = Directory.route(c.local, c.here, c.request_id, %{})
    :ets.insert(c.table, {:now, DateTime.add(c.now, 15, :second)})
    assert {:error, :node_unavailable} = Directory.route(c.local, c.here, c.request_id, %{})
    assert {:ok, %{nodes: [], partial: true}} = Directory.discover(c.ingress, c.nodes)
    :ok = Directory.heartbeat(c.local, c.principal.account_id)
    assert {:ok, _} = Directory.route(c.local, c.here, c.request_id, %{})
    assert {:error, :node_unavailable} = Directory.route(c.ingress, c.list, c.request_id, %{})
  end

  test "incompatible, stale generation, future and foreign records are never dispatched", c do
    {:ok, original} = c.local.store.fetch.(c.list.binding, c.remote.runtime_id)

    for {changes, reason} <- [
          {%{schema: "old"}, :incompatible_version},
          {%{projection: "dev"}, :incompatible_version},
          {%{policy: %{c.list.policy | generation: 8}}, :node_unavailable},
          {%{last_seen: DateTime.add(c.now, 1, :second)}, :node_unavailable},
          {%{deployment: "elsewhere"}, :not_found},
          {%{account_id: c.other.account_id}, :not_found}
        ] do
      :ets.insert(
        c.table,
        {{:row, original.account_id, original.runtime_id}, Map.merge(original, changes)}
      )

      assert {:error, ^reason} = Directory.route(c.ingress, c.list, c.request_id, %{})
      assert {:ok, %{nodes: [_], partial: true}} = Directory.discover(c.ingress, c.nodes)
    end

    :ets.delete(c.table, {:row, original.account_id, original.runtime_id})
    assert {:error, :not_found} = Directory.route(c.ingress, c.list, c.request_id, %{})
    refute_received {:sent, _, _}
  end

  test "one remote dispatch carries normalized arguments and no credentials", c do
    args = %{"action" => "orders.save", "cursor" => "opaque_1"}
    assert {:ok, result} = Directory.route(c.ingress, c.list, c.request_id, args)
    assert result["runtime_id"] == c.remote.runtime_id
    assert_received {:sent, target, packet}
    assert target == c.remote.runtime_id
    assert packet.claims.request.params == Map.put(args, "limit", 10)
    assert packet.claims.grant == c.list
    assert packet.claims.expiry - packet.claims.issued == 2_000_000
    refute inspect(packet) =~ "scopes"
    assert_received {:read, ^target, _}
    assert {:error, :forbidden} = Directory.accept(c.remote, packet)
    refute_received {:read, _, _}
    refute_received {:sent, _, _}
  end

  defp intercept(c) do
    owner = self()

    dir =
      via(c, fn _, packet ->
        send(owner, {:packet, packet})
        :disconnected
      end)

    assert {:error, :node_unavailable} = Directory.route(dir, c.list, c.request_id, %{})
    assert_received {:packet, packet}
    packet
  end

  test "rejects tampering, a different boot after restart, and the wrong transport key", c do
    packet = intercept(c)

    for path <- [
          [:request, :params, "limit"],
          [:request, :request_id],
          [:grant, :actor],
          [:grant, :binding, :account_id],
          [:grant, :binding, :grant_id],
          [:grant, :binding, :grant_generation],
          [:grant, :binding, :token_expires_at],
          [:grant, :binding, :operation],
          [:grant, :binding, :reason],
          [:grant, :policy, :generation],
          [:expiry],
          [:nonce]
        ] do
      assert {:error, :forbidden} =
               Directory.accept(c.remote, put_in(packet, [:claims | path], "changed"))
    end

    assert {:error, :forbidden} =
             Directory.accept(%{c.remote | runtime_id: c.local.runtime_id}, packet)

    assert {:error, :forbidden} =
             Directory.accept(
               put_in(c.remote, [Access.key(:transport), :key], :crypto.strong_rand_bytes(32)),
               packet
             )

    assert {:error, :forbidden} = Directory.accept(c.local, packet)
    refute_received {:read, _, _}
    assert %{result: {:ok, _}} = Directory.accept(c.remote, packet)
  end

  test "target consumes a capability once even under concurrent replay", c do
    packet = intercept(c)

    outcomes =
      1..8 |> Task.async_stream(fn _ -> Directory.accept(c.remote, packet) end) |> Enum.to_list()

    assert Enum.count(outcomes, &match?({:ok, %{result: {:ok, _}}}, &1)) == 1
    assert Enum.count(outcomes, &(&1 == {:ok, {:error, :forbidden}})) == 7
    assert_received {:read, _, _}
    refute_received {:read, _, _}
  end

  test "rejects future and expired capabilities before work", c do
    packet = intercept(c)

    for seconds <- [-1, 2] do
      :ets.insert(c.table, {:now, DateTime.add(c.now, seconds, :second)})
      assert {:error, :deadline} = Directory.accept(c.remote, packet)
    end

    refute_received {:read, _, _}
  end

  test "target authorization is independent and revoked grants release nothing", c do
    packet = intercept(c)
    revoked = %{c.remote | principal: fn _ -> :error end}
    assert %{result: {:error, :forbidden}} = Directory.accept(revoked, packet)
    assert {:error, :forbidden} = Directory.accept(c.remote, packet)
    refute_received {:read, _, _}

    remote = %{
      c.remote
      | read: fn grant, request ->
          :ets.insert(c.table, {:principal, %{c.principal | status: :revoked}})
          c.remote.read.(grant, request)
        end
    }

    dir = via(c, fn _, packet -> Directory.accept(remote, packet) end)
    assert {:error, :forbidden} = Directory.route(dir, c.list, c.request_id, %{})
    assert_received {:read, _, _}
    assert {:error, :forbidden} = Directory.route(c.local, c.here, c.request_id, %{})
    refute_received {:read, _, _}
  end

  test "ingress checks the active policy again after an authenticated reply", c do
    dir =
      via(c, fn _, packet ->
        result = Directory.accept(c.remote, packet)
        :ets.insert(c.table, {:pin, %{c.list.policy | generation: 8}})
        result
      end)

    assert {:error, :forbidden} = Directory.route(dir, c.list, c.request_id, %{})
    assert_received {:read, _, _}
  end

  test "disconnected, substituted and forged responses cannot fall back or return data", c do
    old = Directory.accept(c.remote, intercept(c))
    assert_received {:read, _, _}

    for result <- [:timeout, old, %{old | tag: <<0::256>>}] do
      dir = via(c, fn _, _ -> result end)
      assert {:error, :node_unavailable} = Directory.route(dir, c.list, c.request_id, %{})
    end

    partition = %{c.ingress | transport: %{c.ingress.transport | reachable?: fn _ -> false end}}
    assert {:ok, %{partial: true, nodes: [_]}} = Directory.discover(partition, c.nodes)
    assert {:error, :node_unavailable} = Directory.route(partition, c.list, c.request_id, %{})
    refute_received {:read, _, _}
    refute_received {:sent, _, _}
  end

  test "detail requires the selected observation and a matching, bounded production envelope",
       c do
    detail = grant(c.local, %{c.list.binding | operation: :observation})
    args = %{"id" => c.observation}

    assert {:error, :invalid_request} =
             Directory.route(c.ingress, detail, c.request_id, %{"id" => "obs_1"})

    assert {:ok, _} = Directory.route(c.ingress, detail, c.request_id, args)

    for changes <- [
          %{"operation" => "observations"},
          %{"runtime_id" => c.local.runtime_id},
          %{"deployment" => "other"},
          %{"profile" => "dev"},
          %{"request_id" => "wrong"},
          %{"data" => %{"observation_id" => "wrong"}},
          %{"padding" => String.duplicate("a", 65_536)}
        ] do
      remote = %{
        c.remote
        | read: fn grant, request ->
            {:ok, Map.merge(envelope(grant.binding, request), changes)}
          end
      }

      dir = via(c, fn _, packet -> Directory.accept(remote, packet) end)
      assert {:error, :node_unavailable} = Directory.route(dir, detail, c.request_id, args)
    end
  end

  test "sanitizes adapter failures and cancels blocked reads at the operator ceiling", c do
    broken = %{c.local | read: fn _, _ -> raise "SECRET" end}
    assert {:error, :node_unavailable} = Directory.route(broken, c.here, c.request_id, %{})
    owner = self()
    {s, []} = Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)
    {:ok, policy} = Policy.parse(Keyword.put(s.policy, :limits, %{node_ms: 100}))

    dir = %{
      c.local
      | policy: policy,
        active: fn -> Policy.pin(policy) end,
        read: fn _, _ ->
          send(owner, {:blocked, self()})
          Process.sleep(:infinity)
        end
    }

    :ok = Directory.heartbeat(dir, c.principal.account_id)

    assert {:error, :deadline} =
             Directory.route(dir, grant(dir, c.here.binding), c.request_id, %{})

    assert_received {:blocked, worker}
    ref = Process.monitor(worker)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}
  end

  test "a failed replay reservation or an expired reservation cannot start work", c do
    packet = intercept(c)
    unavailable = %{c.remote.transport | claim: fn _, _, _ -> :error end}
    assert {:error, :forbidden} = Directory.accept(%{c.remote | transport: unavailable}, packet)

    slow = %{
      c.remote.transport
      | claim: fn _, _, _ ->
          :ets.insert(c.table, {:now, DateTime.add(c.now, 2, :second)})
          :ok
        end
    }

    assert {:error, :deadline} = Directory.accept(%{c.remote | transport: slow}, packet)
    refute_received {:read, _, _}
  end

  test "a removed registration invalidates an in-flight reply", c do
    dir =
      via(c, fn _, packet ->
        response = Directory.accept(c.remote, packet)
        :ets.delete(c.table, {:row, c.principal.account_id, c.remote.runtime_id})
        response
      end)

    assert {:error, :not_found} = Directory.route(dir, c.list, c.request_id, %{})
    assert_received {:read, _, _}
    refute_received {:read, _, _}
  end

  test "a blocked worker remains bounded even when its caller disappears", c do
    owner = self()

    dir = %{
      c.local
      | read: fn _, _ ->
          send(owner, {:blocked, self()})
          Process.sleep(:infinity)
        end
    }

    caller = spawn(fn -> Directory.route(dir, c.here, c.request_id, %{}) end)
    assert_receive {:blocked, worker}, 1_000
    ref = Process.monitor(worker)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 2_000
  end
end
