defmodule GoodBase.AccountProfiles.DeploymentTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.{AccountProfiles, AccountProfilesFixtures, Usage}
  alias GoodBase.AccountProfiles.{Command, Config, Reconciler, Store}

  test "activate a canary, expand and restore the file snapshot without losing assignment or usage" do
    %{member: member, other: other, custom: custom} = AccountProfilesFixtures.install!()
    id = member.account.id
    at = AccountProfilesFixtures.at()
    assert AccountProfiles.exposed?(member, :api, "pay_invoice")
    assert {:ok, _} = Usage.consume(id, "exports", 12, "batch", at)

    assert {:ok, _} =
             Store.change(%Command{
               action: "edit",
               profile_id: custom.id,
               label: custom.label,
               values: %{"api.operation.pay_invoice" => "deny"}
             })

    assert {:ok, _} =
             Store.change(%Command{action: "assign", profile_id: custom.id, account_id: id})

    refute AccountProfiles.exposed?(member, :api, "pay_invoice")
    assert AccountProfiles.exposed?(member, :mcp, "pay_invoice")
    assert AccountProfiles.exposed?(%{account: other}, :api, "pay_invoice")
    original = AccountProfilesFixtures.config()
    rollout = Keyword.put(original, :locks, %{"api.group.invoices" => "read_only"})
    generation = Config.current().generation
    assert {:ok, _} = Reconciler.dry_run(rollout)
    assert Config.current().generation == generation
    assert {:ok, _} = Reconciler.apply(generation, rollout)
    refute AccountProfiles.exposed?(%{account: other}, :api, "pay_invoice")
    assert AccountProfiles.exposed?(%{account: other}, :api, "show_invoice")
    assert {:error, _} = Reconciler.apply(generation, original)
    assert {:ok, _} = Reconciler.apply(Config.current().generation, original)
    assert AccountProfiles.exposed?(%{account: other}, :api, "pay_invoice")
    refute AccountProfiles.exposed?(member, :api, "pay_invoice")
    assert {:ok, %{current: 12}} = Usage.status(id, "exports", at)
    assert {:ok, %{current: 2}} = Usage.status(id, "seats", at)
  end
end
