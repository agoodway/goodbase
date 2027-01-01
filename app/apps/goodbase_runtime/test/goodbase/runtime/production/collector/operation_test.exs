defmodule GoodBase.Runtime.Production.Collector.OperationTest do
  use ExUnit.Case, async: false

  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Instrumentation
  alias GoodBase.Runtime.Production.Collector.Operation
  alias GoodBase.Runtime.Production.OperationDetail

  @events [[:goodbase, :operation, :start], [:goodbase, :operation, :stop]]

  setup do
    [account, user, member] = for _ <- 1..3, do: Ecto.UUID.generate()

    scope = %Scope{
      account: %Account{id: account, status: :active},
      user: %User{id: user},
      account_user: %AccountUser{id: member, account_id: account, user_id: user}
    }

    test = self()
    id = {__MODULE__, test}

    :telemetry.attach_many(
      id,
      @events,
      fn [_, _, phase], measurements, metadata, _ ->
        if self() == test do
          Process.put(id, Operation.observe(Process.get(id), phase, measurements, metadata))
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    %{scope: scope, membership: {account, user, member}, key: id}
  end

  test "completes every core outcome", %{scope: scope, membership: membership, key: key} do
    assert OperationDetail.build?(Instrumentation.build_id())

    for outcome <- Instrumentation.outcomes() do
      Process.put(key, Operation.arm({"members.invite", 1}, membership))
      classify = [classify: fn _ -> outcome end]
      Instrumentation.operation(scope, "members.invite", classify, fn -> :ok end)
      expected = Atom.to_string(outcome)

      detail = Operation.supplement(Process.get(key), 86_400_000_000)

      assert match?(%{"status" => "complete", "outcome" => ^expected}, detail),
             "Collector.Operation rejects the core outcome #{inspect(outcome)}: #{inspect(detail)}"

      assert OperationDetail.valid?(detail, 86_400_000_000)
    end
  end
end
