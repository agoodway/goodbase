defmodule GoodBase.Spending.OperationTest do
  use ExUnit.Case, async: false

  alias GoodBase.{Spending, SpendingFixtures, TestEnv}
  alias GoodBase.Spending.{Coverage, Gate, Operation, Price}

  test "legacy defaults preserve all other operation fields" do
    legacy = Map.drop(SpendingFixtures.operation("other", %{timeout: 5}), [:category, :authority])

    for {name, category} <- [
          {"agent.bot.model", "agent"},
          {"agentic.v1", "other"},
          {"task", "other"}
        ] do
      assert {:ok, normalized} = Operation.normalize(name, legacy)
      assert normalized == Map.put(legacy, :category, category)
    end

    TestEnv.put_env_on_exit(:goodbase, Spending, categories: ["translation"])
    op = SpendingFixtures.operation("translation", %{timeout: 5})
    assert {:ok, ^op} = Operation.normalize("agent.external", op)
  end

  test "invalid identities, adapters and prices fail closed" do
    op = SpendingFixtures.operation("agent", %{timeout: 5})
    assert {:error, :unpriced} = Operation.normalize("bad name", op)

    for invalid <- [
          nil,
          %{},
          Map.delete(op, :rule),
          %{op | category: nil},
          %{op | category: "missing"},
          %{op | authority: String},
          %{op | adapter: String},
          %{op | adapter: nil},
          %{op | provider: ""},
          %{op | policy: nil},
          %{op | policy: %{op.policy | tools: ["dup", "dup"]}},
          %{op | timeout: 0},
          %{op | secret: "short"},
          %{op | maximum: %{"tokens" => 9_223_372_036_854_775_808}},
          %{op | lines: %{}}
        ] do
      assert {:error, :unpriced} = Operation.normalize("agent.example", invalid)
    end
  end

  test "rounds increments before blocks and rejects overflow" do
    line = %{"block" => 3, "rate" => 5, "increment" => 2, "minimum" => 0}
    assert {:ok, %{"money" => 7}} = Price.charge(%{"tokens" => line}, %{"tokens" => 3})

    assert {:error, :unpriced} =
             Price.charge(%{"tokens" => line}, %{"tokens" => 9_223_372_036_854_775_807})
  end

  test "merging immutable registrations requires unique names and explicit categories" do
    op = SpendingFixtures.operation("agent", %{timeout: 5})
    a = %{"agent.a" => op}
    b = %{"agent.b" => op}
    assert Operation.merge!([a, b]) == Map.merge(a, b)
    assert_raise ArgumentError, fn -> Operation.merge!([a, a]) end

    assert_raise ArgumentError, fn ->
      Operation.merge!([%{"agent.a" => Map.delete(op, :category)}])
    end
  end

  test "lookup remains registered when rates expire and dispatch stops" do
    op = SpendingFixtures.operation("support", %{ends: 1, timeout: 5})
    SpendingFixtures.install(%{"chat" => op}, enabled: false)
    assert Gate.operation("chat") == nil
    assert Gate.registered("chat") == op
    assert Gate.registered("missing") == nil
  end

  test "coverage is opt-in by UUID, rejects malformed lists and canonicalizes case" do
    id = Ecto.UUID.generate()
    TestEnv.put_env_on_exit(:goodbase, Spending, [])
    refute Coverage.required?(id)
    TestEnv.merge_keyword_env(:goodbase, Spending, covered_account_ids: [String.upcase(id)])
    assert Coverage.required?(id)
    refute Coverage.required?(Ecto.UUID.generate())

    for invalid <- [nil, id, [nil], [id, "bad"], ["1234567890123456"]] do
      TestEnv.merge_keyword_env(:goodbase, Spending, covered_account_ids: invalid)
      assert_raise ArgumentError, fn -> Coverage.required?(id) end
    end
  end

  test "recorded transport enforces wire identity, one attempt and ambiguous evidence" do
    id = Ecto.UUID.generate()
    wire = %{body: "encoded", call_id: id, retry: false, redirect: false, in_transaction?: false}

    check = fn result, sends ->
      GoodBase.SpendingConformance.assert_attempt({result, sends}, "encoded", id, :unknown)
    end

    assert check.({:unknown, nil}, [wire])

    for sends <- [
          [],
          [wire, wire],
          [%{wire | body: "changed"}],
          [%{wire | call_id: Ecto.UUID.generate()}],
          [%{wire | retry: true}],
          [%{wire | redirect: true}]
        ] do
      assert_raise ExUnit.AssertionError, fn -> check.({:unknown, nil}, sends) end
    end

    assert_raise ExUnit.AssertionError, fn -> check.({:unbilled, id}, [wire]) end
  end
end
