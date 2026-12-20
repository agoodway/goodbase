defmodule GoodBase.AccountProfiles.CatalogTest do
  use ExUnit.Case, async: false
  alias GoodBase.AccountProfiles.{Catalog, Definition, Operation, Resolver}

  def definitions, do: [%Definition{key: "days", kind: :setting, type: :integer, default: 10}]
  def operations, do: [%Operation{surface: :api, id: "edit", group: "files", write: true}]

  setup do
    for key <- [:extra_profile_operations, :extra_profile_sources] do
      old = Application.fetch_env(:goodbase, key)

      on_exit(fn ->
        case old do
          {:ok, value} -> Application.put_env(:goodbase, key, value)
          :error -> Application.delete_env(:goodbase, key)
        end
      end)

      Application.put_env(:goodbase, key, test: __MODULE__)
    end

    :ok
  end

  test "provider removal leaves dormant values ready for restoration" do
    layers = %{global: %{"days" => 4}}
    assert {:error, _} = Catalog.validate("days", "4")
    assert :ok = Catalog.validate("api.operation.edit", "read_only")
    Application.put_env(:goodbase, :extra_profile_sources, test: false)
    assert :error = Catalog.fetch("days")
    assert {:error, _} = Catalog.validate("days", 4)
    Application.put_env(:goodbase, :extra_profile_sources, test: __MODULE__)
    assert {:ok, d} = Catalog.fetch("days")
    assert {:ok, %{value: 4}} = Resolver.decide(d, layers)
  end

  test "ambiguous identities are rejected" do
    for key <- [:extra_profile_sources, :extra_profile_operations] do
      Application.put_env(:goodbase, key, test: __MODULE__, other: __MODULE__)
      assert_raise ArgumentError, ~r/duplicate/, fn -> Catalog.definitions() end
      Application.put_env(:goodbase, key, test: __MODULE__)
    end
  end

  test "alert policies accept known settings only" do
    assert :ok =
             Catalog.validate("alerts", %{
               "assignment" => true,
               "thresholds" => [50, 100],
               "recipients" => ["operators"]
             })

    for value <- [
          %{"thresholds" => [101]},
          %{"recipients" => ["everyone"]},
          %{"blocked" => 0},
          %{"unknown" => false}
        ] do
      assert {:error, _} = Catalog.validate("alerts", value)
    end
  end
end
