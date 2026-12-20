defmodule GoodBase.AccountProfiles.ReconcilerTest do
  use GoodBase.DataCase
  import GoodBase.AccountsFixtures
  alias GoodBase.AccountProfiles.{Command, Config, Reconciler, Store}

  @basic %{key: "basic", label: "Basic", ownership: :managed, values: %{"api" => "deny"}}
  @pro %{key: "pro", label: "Pro", ownership: :customizable, values: %{}}
  @opts [default: "basic", profiles: [@basic, @pro]]

  test "dry runs, stale deployments and invalid imports leave the active generation untouched" do
    assert {:ok, %{generation: 0}} = Reconciler.apply(0, [])
    assert {:ok, %{added: ["basic", "pro"]}} = Reconciler.dry_run(@opts)
    assert Config.current().generation == 0
    assert {:ok, %{generation: 1}} = Reconciler.apply(0, @opts)
    assert {:ok, %{generation: 1}} = Reconciler.apply(1, @opts)
    assert {:error, :stale_generation} = Reconciler.apply(0, [])
    assert {:error, _} = Reconciler.apply(1, values: %{"unknown" => true})
    assert {:error, _} = Reconciler.apply(1, profiles: [@basic, @basic])
    assert Config.current().generation == 1
  end

  test "implicit users of a missing default retain access until reviewed restoration" do
    a = account_fixture()
    b = account_fixture()
    assert {:ok, _} = Reconciler.apply(0, @opts)
    profile = Store.profile(a.id)

    assert {:ok, 1} =
             Store.change(%Command{action: "assign", profile_id: profile.id, account_id: b.id})

    assert {:error, :replacement_required} = Reconciler.apply(1, [])
    assert {:ok, _} = Reconciler.apply(1, profiles: [@pro], default: "pro")

    for id <- [a.id, b.id] do
      assert Store.profile(id).state == "orphaned"
      assert Store.layers(id, DateTime.utc_now()).profile_file == @basic.values
    end

    other = account_fixture()
    assert Store.profile(other.id).key == "pro"

    assert {:error, :inactive_profile} =
             Store.change(%Command{
               action: "assign",
               profile_id: profile.id,
               account_id: other.id
             })

    opts = [profiles: [%{@basic | label: "New"}, @pro], default: "pro"]
    assert {:error, :review_required} = Reconciler.apply(2, opts)
    assert {:ok, _} = Reconciler.apply(2, [reviewed: ["basic"]] ++ opts)
    assert %{state: "active", label: "New"} = Store.profile(a.id)
  end

  test "misspelled file options cannot silently remove restrictions" do
    assert {:error, _} = Reconciler.apply(0, lock: %{"api" => "deny"})
    assert {:error, _} = Reconciler.apply(0, profiles: [Map.put(@basic, :valus, %{})])
    assert Config.current().generation == 0
  end
end
