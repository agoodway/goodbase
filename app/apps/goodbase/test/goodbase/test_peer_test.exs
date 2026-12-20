defmodule GoodBase.TestPeerTest do
  use ExUnit.Case, async: true

  alias Ecto.Adapters.Postgres
  alias GoodBase.Repo
  alias GoodBase.TestPeer

  test "independent peers retain their settings and committed rows across a partition" do
    with_pair(fn left, right ->
      refute left.node == right.node
      refute left.database == right.database

      for {peer, role} <- [{left, :caller}, {right, :worker}] do
        refute peer.database == Repo.config()[:database]
        assert TestPeer.call(peer, Application, :fetch_env!, [:goodbase, :peer_role]) == role
        query(peer, "CREATE TABLE marker AS SELECT '#{role}' AS role")
      end

      assert_connected(left, right)
      assert :ok = TestPeer.disconnect(left, right)
      assert TestPeer.call(left, Node, :list, []) == []
      assert TestPeer.call(right, Node, :list, []) == []
      assert_connected(left, right)

      assert query(left, "SELECT current_database(), role FROM marker") == [
               [left.database, "caller"]
             ]

      assert query(right, "SELECT current_database(), role FROM marker") == [
               [right.database, "worker"]
             ]
    end)

    assert_cleaned_up()
  end

  test "a failing callback stops both peers and drops their databases" do
    assert_raise RuntimeError, "failed after commit", fn ->
      with_pair(fn left, right ->
        assert_connected(left, right)
        query(right, "CREATE TABLE marker (id integer)")
        raise "failed after commit"
      end)
    end

    assert_cleaned_up()
  end

  defp with_pair(fun) do
    TestPeer.with_peer([goodbase: [peer_role: :caller]], fn left ->
      TestPeer.with_peer([goodbase: [peer_role: :worker]], fn right ->
        send(self(), {:peer, left, Process.monitor(left.pid)})
        send(self(), {:peer, right, Process.monitor(right.pid)})
        fun.(left, right)
      end)
    end)
  end

  defp assert_connected(left, right) do
    assert :ok = TestPeer.connect(left, right)
    assert TestPeer.call(left, :erpc, :call, [right.node, Node, :self, []]) == right.node
    assert TestPeer.call(right, Node, :list, []) == [left.node]
  end

  defp query(peer, sql), do: TestPeer.call(peer, Repo, :query!, [sql]).rows

  defp assert_cleaned_up do
    {:ok, names} = :net_adm.names(~c"127.0.0.1")

    for _ <- 1..2 do
      assert_received {:peer, %{pid: pid, node: name, database: database}, ref}
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      [short, _] = String.split(Atom.to_string(name), "@")
      refute List.keymember?(names, String.to_charlist(short), 0)

      assert :down ==
               Postgres.storage_status(Keyword.put(Repo.config(), :database, database))
    end
  end
end
