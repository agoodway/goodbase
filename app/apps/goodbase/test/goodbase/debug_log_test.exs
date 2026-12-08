defmodule GoodBase.DebugLogTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.DebugLogFixtures

  alias GoodBase.Accounts
  alias GoodBase.DebugLog
  alias GoodBase.DebugLog.Entry

  defp ids(entries), do: Enum.map(entries, & &1.id)

  describe "list/1" do
    test "returns entries newest first" do
      older = entry_fixture(occurred_at: ~U[2026-12-01 10:00:00.000000Z])
      newer = entry_fixture(occurred_at: ~U[2026-12-01 11:00:00.000000Z])

      assert ids(DebugLog.list()) == [newer.id, older.id]
      assert [%Entry{}, %Entry{}] = DebugLog.list([])
    end

    test ":event narrows to one stored event name" do
      match = entry_fixture(event: "my_app.a.stop")
      entry_fixture(event: "my_app.b.stop")

      assert ids(DebugLog.list(event: "my_app.a.stop")) == [match.id]
    end

    test ":level narrows to one level" do
      match = entry_fixture(level: "error")
      entry_fixture(level: "info")

      assert ids(DebugLog.list(level: "error")) == [match.id]
    end

    test ":account_id narrows to one account" do
      account_id = Ecto.UUID.generate()
      match = entry_fixture(account_id: account_id)
      entry_fixture(account_id: Ecto.UUID.generate())
      entry_fixture()

      assert ids(DebugLog.list(account_id: account_id)) == [match.id]
    end

    test ":correlation_id narrows to one correlation id" do
      match = entry_fixture(correlation_id: "req-1")
      entry_fixture(correlation_id: "req-2")
      entry_fixture()

      assert ids(DebugLog.list(correlation_id: "req-1")) == [match.id]
    end

    test ":since and :until are inclusive" do
      at = fn hour -> DateTime.new!(~D[2026-12-01], Time.new!(hour, 0, 0, {0, 6})) end
      [_e9, e10, e11, e12, _e13] = for hour <- 9..13, do: entry_fixture(occurred_at: at.(hour))

      assert ids(DebugLog.list(since: at.(10), until: at.(12))) == [e12.id, e11.id, e10.id]
      assert length(DebugLog.list(since: at.(12))) == 2
      assert length(DebugLog.list(until: at.(10))) == 2
    end

    test "filters combine" do
      match = entry_fixture(event: "a.b", level: "error")
      entry_fixture(event: "a.b", level: "info")
      entry_fixture(event: "c.d", level: "error")

      assert ids(DebugLog.list(event: "a.b", level: "error")) == [match.id]
    end

    test "an option set to nil is ignored" do
      entry = entry_fixture()

      assert ids(
               DebugLog.list(
                 event: nil,
                 level: nil,
                 account_id: nil,
                 correlation_id: nil,
                 since: nil,
                 until: nil,
                 before: nil,
                 limit: nil
               )
             ) == [entry.id]
    end

    test ":limit defaults to 50 and is clamped to 1..100" do
      for _ <- 1..105, do: entry_fixture()

      assert length(DebugLog.list()) == 50
      assert length(DebugLog.list(limit: 500)) == 100
      assert length(DebugLog.list(limit: 0)) == 1
      assert length(DebugLog.list(limit: 3)) == 3
    end

    test "an unknown option raises" do
      assert_raise ArgumentError, ~r/unknown/, fn -> DebugLog.list(account: "x") end
    end

    test "paging over entries that share a timestamp returns each once" do
      at = ~U[2026-12-01 10:00:00.000000Z]
      ids = for _ <- 1..7, do: entry_fixture(occurred_at: at).id
      page1 = DebugLog.list(limit: 3)
      last = List.last(page1)
      page2 = DebugLog.list(limit: 3, before: {last.occurred_at, last.id})
      last2 = List.last(page2)
      page3 = DebugLog.list(limit: 3, before: {last2.occurred_at, last2.id})
      assert Enum.sort(Enum.map(page1 ++ page2 ++ page3, & &1.id)) == Enum.sort(ids)
    end

    test "paging crosses timestamps in order" do
      entries =
        for minute <- 1..5 do
          entry_fixture(
            occurred_at: DateTime.new!(~D[2026-12-01], Time.new!(10, minute, 0, {0, 6}))
          )
        end

      [e1, e2, e3, e4, e5] = entries
      page1 = DebugLog.list(limit: 2)
      assert ids(page1) == [e5.id, e4.id]

      last = List.last(page1)
      assert ids(DebugLog.list(limit: 2, before: {last.occurred_at, last.id})) == [e3.id, e2.id]
      assert ids(DebugLog.list(before: {e2.occurred_at, e2.id})) == [e1.id]
    end
  end

  describe "get/1" do
    test "returns the entry" do
      entry = entry_fixture(data: %{"a" => 1})
      assert {:ok, %Entry{data: %{"a" => 1}} = found} = DebugLog.get(entry.id)
      assert found.id == entry.id
    end

    test "an unknown id and a value that is not a UUID are not found" do
      assert DebugLog.get(Ecto.UUID.generate()) == {:error, :not_found}
      assert DebugLog.get("nope") == {:error, :not_found}
      assert DebugLog.get(nil) == {:error, :not_found}
      assert DebugLog.get(42) == {:error, :not_found}
    end
  end

  describe "Accounts.account_names/1" do
    test "maps ids to names and skips unknown ids" do
      a = account_fixture(name: "Acme")
      b = account_fixture(name: "Globex")

      assert Accounts.account_names([a.id, b.id, Ecto.UUID.generate()]) ==
               %{a.id => "Acme", b.id => "Globex"}

      assert Accounts.account_names([]) == %{}
    end
  end
end
