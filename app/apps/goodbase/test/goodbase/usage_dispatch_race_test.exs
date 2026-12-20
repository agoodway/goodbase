if (System.get_env("MIX_TEST_PARTITION") || "") =~ ~r/^_spending_race_[0-9]+$/ do
  defmodule GoodBase.UsageDispatchRaceTest do
    use ExUnit.Case, async: false
    import GoodBase.AccountsFixtures
    alias Ecto.Adapters.SQL.Sandbox
    alias GoodBase.{Repo, Usage}
    alias GoodBase.Usage.Ledger

    @tag :committed
    test "unlimited dispatches advance once per request while another connection owns the meter lock" do
      id = Sandbox.unboxed_run(Repo, fn -> account_fixture().id end)
      at = ~U[2028-02-01 12:00:00Z]

      Sandbox.unboxed_run(Repo, fn ->
        assert :ok =
                 Ledger.serialized(id, "usage.api", at, fn _ ->
                   tasks =
                     for _ <- 1..4 do
                       Task.async(fn ->
                         Sandbox.unboxed_run(Repo, fn ->
                           Usage.dispatch(id, "usage.api", at)
                         end)
                       end)
                     end

                   assert Enum.sort(Task.await_many(tasks)) == [ok: 1, ok: 2, ok: 3, ok: 4]
                   :ok
                 end)
      end)
    end
  end
end
