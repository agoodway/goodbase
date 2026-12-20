defmodule GoodBase.AccountProfiles.ResolverTest do
  use GoodBase.DataCase, async: true
  alias GoodBase.AccountProfiles.{Definition, Exposure, Operation, Resolver}

  test "each layer wins until removed, preserving zero and unlimited" do
    limit = %Definition{key: "count", kind: :limit, default: "unlimited"}

    order = [
      :locks,
      :temporary,
      :permanent,
      :profile_admin,
      :profile_file,
      :global,
      :installation
    ]

    layers = Map.new(Enum.with_index(order), fn {name, n} -> {name, %{"count" => n}} end)

    final =
      Enum.reduce(Enum.with_index(order), layers, fn {source, n}, acc ->
        assert {:ok, d} = Resolver.decide(limit, acc)
        assert {d.value, d.source, d.locked} == {n, source, source == :locks}
        Map.delete(acc, source)
      end)

    assert {:ok, %{source: :builtin, value: "unlimited"}} = Resolver.decide(limit, final)

    assert {:ok, %{value: false}} =
             Resolver.decide(%Definition{key: "flag", kind: :capability, default: true}, %{
               global: %{"flag" => false}
             })
  end

  test "specificity is local to a layer, broader locks restrict, read-only follows the operation" do
    layers = %{
      installation: %{"api" => "deny", "mcp" => "allow"},
      global: %{
        "api.operation.edit" => "allow",
        "api.group.files" => "deny",
        "mcp" => "read_only"
      }
    }

    assert permitted(layers, :api, "edit", true)
    refute permitted(layers, :mcp, "edit", true)
    assert permitted(layers, :mcp, "list", false)
    refute permitted(layers, :api, "new", false)
    refute permitted(Map.put(layers, :permanent, %{"api" => "deny"}), :api, "edit", true)
    locks = %{"api.operation.edit" => "allow", "api" => "read_only"}
    refute permitted(Map.put(layers, :locks, locks), :api, "edit", true)
    assert permitted(Map.put(layers, :locks, locks), :api, "edit", false)
  end

  defp permitted(layers, surface, id, write) do
    op = %Operation{surface: surface, id: id, group: "files", write: write}
    {:ok, d} = Resolver.decide(Definition.operation(op), layers)
    Exposure.allowed?(d, op)
  end

  test "expiration is exclusive at the precise transition without a scheduled job" do
    id = GoodBase.AccountsFixtures.account_fixture().id
    at = ~U[2026-12-10 00:00:00.000000Z]

    Repo.insert!(%GoodBase.AccountProfiles.Override{
      account_id: id,
      key: "usage.api",
      value: %{"value" => 0},
      expires_at: at
    })

    assert {:ok, %{value: 0, source: :temporary, next_transition: ^at}} =
             Resolver.resolve(id, "usage.api", DateTime.add(at, -1, :microsecond))

    assert {:ok, %{value: "unlimited", source: :builtin, next_transition: nil}} =
             Resolver.resolve(id, "usage.api", at)
  end
end
