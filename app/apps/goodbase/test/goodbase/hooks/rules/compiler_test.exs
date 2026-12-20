defmodule GoodBase.Hooks.RuleEngine.CompilerTest do
  use ExUnit.Case, async: true
  alias GoodBase.Hooks.Handler
  alias GoodBase.Hooks.RuleEngine.{Compiler, Delivery, Lineage, Predicate}

  @field %{
    type: :integer,
    required: false,
    nullable: true,
    predicate: true,
    mapping: true,
    durable: true
  }
  @fields %{"f" => @field}
  @choice %{
    handler: %Handler{key: "sample.event", kind: :emit, id: "copy", version: 1},
    fields: @fields,
    inputs: %{"n" => %{type: :integer, from: ["f"], required: false, nullable: true}}
  }
  @doc_map %{
    "format" => 1,
    "hook" => "sample.event",
    "hook_version" => 1,
    "priority" => 999,
    "when" => %{"always" => true},
    "then" => %{
      "kind" => "action",
      "provider" => "host",
      "key" => "copy",
      "version" => 1,
      "inputs" => %{"n" => %{"field" => "f"}}
    }
  }
  defp compile(doc, choice \\ @choice),
    do: Compiler.compile(doc, %{{"sample.event", "copy"} => choice})

  defp leaf(op, value), do: %{"field" => "f", "op" => op, "value" => value}

  test "closed JSON, duplicate keys, byte limits and unreachable branches" do
    assert {:ok, @doc_map} = Compiler.decode(Jason.encode!(@doc_map))

    for raw <- [
          ~s({"a":{"x":1,"x":2}}),
          "1.0",
          "9223372036854775808",
          <<255>>,
          String.duplicate(" ", 16_384) <> "1"
        ] do
      assert {:error, _} = Compiler.decode(raw)
    end

    assert {:ok, 1} = Compiler.decode(String.duplicate(" ", 16_383) <> "1")
    assert {:ok, _} = Compiler.decode(Jason.encode!(String.duplicate("x", 1024)))
    assert {:error, _} = Compiler.decode(Jason.encode!(String.duplicate("x", 1025)))
    assert {:error, _} = compile(Map.put(@doc_map, "grant", "secret"))
    assert {:error, _} = compile(put_in(@doc_map, ["then", "mode"], "sync"))

    assert {:error, _} =
             compile(
               put_in(@doc_map, ["when"], %{"any" => [%{"always" => true}, leaf("eq", false)]})
             )
  end

  test "comparison operators preserve absent and null under negation" do
    for {op, v} <- [
          {"eq", 5},
          {"neq", 4},
          {"gt", 4},
          {"gte", 5},
          {"lt", 6},
          {"lte", 5},
          {"in", [1, 5]}
        ] do
      x = leaf(op, v)
      assert :ok = Predicate.validate(x, @fields)
      assert {true, _} = Predicate.evaluate(x, %{"f" => 5})

      for s <- [%{}, %{"f" => nil}] do
        assert {:unknown, _} = Predicate.evaluate(%{"not" => x}, s)

        assert {false, _} =
                 Predicate.evaluate(%{"all" => [x, %{"not" => %{"always" => true}}]}, s)

        assert {true, _} = Predicate.evaluate(%{"any" => [x, %{"always" => true}]}, s)
      end
    end

    for op <- ~w(exists is_null) do
      x = %{"op" => op, "field" => "f"}
      assert :ok = Predicate.validate(x, @fields)
      assert {true, _} = Predicate.evaluate(x, %{"f" => nil})
      assert {false, _} = Predicate.evaluate(x, %{})
      assert elem(Predicate.evaluate(x, %{"f" => 1}), 0) == (op == "exists")
    end
  end

  test "node depth, count and membership boundaries" do
    x = leaf("in", Enum.to_list(1..20))
    deep = Enum.reduce(1..4, x, fn _, a -> %{"not" => a} end)
    assert :ok = Predicate.validate(deep, @fields)
    assert {:error, _} = Predicate.validate(%{"not" => deep}, @fields)
    assert :ok = Predicate.validate(%{"all" => List.duplicate(x, 31)}, @fields)
    assert {:error, _} = Predicate.validate(%{"all" => List.duplicate(x, 32)}, @fields)
    assert {:error, _} = Predicate.validate(leaf("in", Enum.to_list(1..21)), @fields)
  end

  test "optional export omits absence and honors explicit null, defaults and export rights" do
    assert {:ok, p} = compile(@doc_map)

    for s <- [%{}, %{"f" => nil}, %{"f" => 4}] do
      assert {:ok, r} = Compiler.evaluate(p, s)
      assert r.inputs == Map.new(s, fn {_, v} -> {"n", v} end)
    end

    assert {:ok, p} = compile(@doc_map, put_in(@choice, [:inputs, "n", :default], 7))
    assert {:ok, %{inputs: %{"n" => 7}}} = Compiler.evaluate(p, %{})

    for c <- [
          put_in(@choice, [:fields, "f", :durable], false),
          put_in(@choice, [:inputs, "n", :from], []),
          put_in(@choice, [:inputs, "n", :required], true),
          put_in(@choice, [:inputs, "n", :nullable], false)
        ] do
      assert {:error, _} = compile(@doc_map, c)
    end
  end

  test "lineage restores siblings and caps repeated frames and child matches" do
    [a, b, c, d, e] = Enum.map(1..5, fn _ -> Ecto.UUID.generate() end)
    {:ok, root} = Lineage.push(a)
    {:ok, branch} = Lineage.within(root, fn -> Lineage.push(b) end)
    assert Lineage.valid?(branch, b)

    Lineage.within(branch, fn ->
      assert {:error, :cycle} = Lineage.push(a)

      for _ <- 1..8 do
        assert {:ok, child} = Lineage.push(c)
        assert Enum.take(child, 2) == branch
      end

      assert {:error, :child_limit} = Lineage.push(c)
    end)

    assert {:ok, [_]} = Lineage.push(a)
    {:ok, third} = Lineage.within(branch, fn -> Lineage.push(c) end)
    {:ok, fourth} = Lineage.within(third, fn -> Lineage.push(d) end)
    Lineage.within(fourth, fn -> assert {:error, :cycle} = Lineage.push(e) end)
  end

  test "non-rule delivery keeps the supplied host and plugin policy" do
    gate = Delivery.compose(fn e, t, run -> {e, t.owner, run.()} end)

    for owner <- [:host, {:plugin, "acme"}] do
      assert {:event, ^owner, :called} =
               gate.(:event, %{owner: owner, rule: nil}, fn -> :called end)
    end
  end
end
