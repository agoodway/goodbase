defmodule GoodBase.Runtime.Observation.Jobs.AssociationsTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Observation.Jobs.Associations

  test "lookup excludes future, expired and ambiguous edges without extending the lease" do
    edges = Associations.new()
    assert :ok = Associations.put(edges, "run", "root", "span", 5)
    refute Associations.get(edges, "run", 4)
    assert Associations.get(edges, "run", 5) == {"root", "span"}
    assert Associations.get(edges, "run", 300_000_004) == {"root", "span"}
    refute Associations.get(edges, "run", 300_000_005)
    assert Associations.expire(edges, 300_000_005) == 1
    assert :ok = Associations.put(edges, "run", "root", "one", 400_000_000)
    assert :ok = Associations.put(edges, "run", "other", "two", 400_000_001)
    refute Associations.get(edges, "run", 400_000_002)
  end

  test "pressure evicts only the oldest live mapping and counts the loss" do
    edges = Associations.new()

    for n <- 1..1024 do
      assert :ok = Associations.put(edges, Integer.to_string(n), "root", "span", n)
    end

    assert :mapping_lost = Associations.put(edges, "new", "root", "new_span", 1025)
    refute Associations.get(edges, "1", 1026)
    assert Associations.get(edges, "2", 1026) == {"root", "span"}
    assert Associations.get(edges, "new", 1026) == {"root", "new_span"}
    assert :ok = Associations.put(edges, "later", "root", "later_span", 300_000_002)
    refute Associations.get(edges, "2", 300_000_002)
    assert Associations.get(edges, "3", 300_000_002) == {"root", "span"}
    assert Associations.get(edges, "later", 300_000_002) == {"root", "later_span"}
    assert Associations.expire(edges, 600_000_002) == 1024
  end
end
