if (System.get_env("MIX_TEST_PARTITION") || "") =~ ~r/^_spending_race_[0-9]+$/ do
  defmodule GoodBase.Spending.FinancialRaceTest do
    use ExUnit.Case, async: false
    import GoodBase.AccountsFixtures
    alias Ecto.Adapters.SQL.Sandbox
    alias GoodBase.{Authorization, Repo, Spending, SpendingFixtures}

    alias GoodBase.AccountProfiles
    alias GoodBase.AccountProfiles.{Command, Override}
    @usd 1_000_000_000
    @limits %{"money" => 200 * @usd, "calls" => 100}

    def authorize(_, _), do: :ok
    def bound(n, _), do: {:ok, %{"tokens" => n}}
    def send_once(n, l, id), do: SpendingFixtures.send_once(n, l, id)

    @tag :committed
    test "independent connections share the last two dollars across categories" do
      operations =
        Map.new(~w(agent support search), fn category ->
          {category,
           SpendingFixtures.operation(category, %{
             adapter: __MODULE__,
             lines: %{
               "tokens" => %{"rate" => @usd, "block" => 1, "increment" => 1, "minimum" => 0}
             },
             lifetime: @limits,
             price_ceiling: 100 * @usd,
             maximum: %{"tokens" => 100}
           })}
        end)

      SpendingFixtures.install(operations)

      {scope, ids, admin} =
        Sandbox.unboxed_run(Repo, fn ->
          admin = user_scope_fixture(superadmin_fixture())
          user = user_fixture()
          a = account_fixture()
          account_user_fixture(user, a, :owner)
          {:ok, s} = Authorization.load_scope(user_scope_fixture(user), a)

          for target <- [
                "installation",
                "principal/" <> user.id,
                "account/" <> a.id,
                "provider/recording",
                "sku/tiny"
              ] do
            assert {:ok, 1} = Spending.set_policy(admin, target, 0, @limits, "test")
          end

          for {suffix, n} <- [
                {"total", 100},
                {"category.agent", 75},
                {"category.support", 20},
                {"category.search", 15}
              ] do
            Repo.insert!(%Override{
              account_id: a.id,
              key: "spending.monthly." <> suffix,
              value: %{"value" => n * @usd}
            })
          end

          ids =
            for {name, n} <- [{"agent", 70}, {"support", 18}, {"search", 10}], into: %{} do
              assert {:ok, 1} =
                       Spending.set_policy(
                         admin,
                         "operation/" <> a.id <> "/" <> name,
                         0,
                         @limits,
                         "test"
                       )

              assert {:ok, id} = Spending.open(s, name, Ecto.UUID.generate())
              assert {:ok, :success, _} = Spending.call(s, id, 1, n)
              assert_received {:sent, _, _, _, false}
              {name, id}
            end

          {s, ids, admin}
        end)

      supervisor = start_supervised!(Task.Supervisor)
      parent = self()

      preview =
        Task.Supervisor.async(supervisor, fn ->
          Sandbox.unboxed_run(Repo, fn -> hold_preview(parent, admin, scope.account.id) end)
        end)

      assert_receive :preview_ready, 5000

      tasks =
        for name <- ~w(agent search) do
          Task.Supervisor.async(supervisor, fn ->
            Sandbox.unboxed_run(Repo, fn ->
              send(parent, :ready)

              receive do
                :go -> Spending.call(scope, ids[name], 2, 2)
              end
            end)
          end)
        end

      for _ <- tasks, do: assert_receive(:ready, 3000)
      for task <- tasks, do: send(task.pid, :go)
      results = Task.await_many(tasks)
      send(preview.pid, :release)
      assert {:ok, :released} = Task.await(preview)
      assert Enum.count(results, &match?({:ok, :success, _}, &1)) == 1
      assert Enum.count(results, &match?({:error, :period_limit, %{window: "monthly"}}, &1)) == 1
      assert_received {:sent, _, _, _, false}
      refute_received {:sent, _, _, _, _}

      race_installation(admin, supervisor)

      Sandbox.unboxed_run(Repo, fn ->
        assert {:ok, :balanced} = Spending.verify(admin, false, "verify")
      end)
    end

    defp race_installation(admin, supervisor) do
      pairs =
        Sandbox.unboxed_run(Repo, fn ->
          assert {:ok, 2} =
                   Spending.set_policy(
                     admin,
                     "installation",
                     1,
                     %{@limits | "money" => 102 * @usd},
                     "last-two"
                   )

          Enum.map(1..2, fn _ -> independent_payer(admin) end)
        end)

      parent = self()

      tasks =
        for {scope, id} <- pairs do
          Task.Supervisor.async(supervisor, fn -> race_payer(parent, scope, id) end)
        end

      for _ <- tasks, do: assert_receive(:ready, 3000)
      for task <- tasks, do: send(task.pid, :go)
      results = Task.await_many(tasks)
      assert Enum.count(results, &match?({:ok, :success, _}, &1)) == 1
      assert Enum.count(results, &match?({:error, :daily_limit, %{window: "daily"}}, &1)) == 1
      assert_received {:sent, _, _, _, false}
      refute_received {:sent, _, _, _, _}

      Sandbox.unboxed_run(Repo, fn ->
        assert {:ok, %{used: %{"money" => used}}} = Spending.policy(admin, "installation")
        assert used == 102 * @usd
      end)
    end

    defp independent_payer(admin) do
      user = user_fixture()
      a = account_fixture()
      account_user_fixture(user, a, :owner)
      {:ok, s} = Authorization.load_scope(user_scope_fixture(user), a)

      for target <- [
            "principal/" <> user.id,
            "account/" <> a.id,
            "operation/" <> a.id <> "/agent"
          ] do
        assert {:ok, 1} = Spending.set_policy(admin, target, 0, @limits, "test")
      end

      assert {:ok, id} = Spending.open(s, "agent", Ecto.UUID.generate())
      {s, id}
    end

    defp race_payer(parent, scope, id),
      do: Sandbox.unboxed_run(Repo, fn -> compete(parent, scope, id) end)

    defp compete(parent, scope, id) do
      send(parent, :ready)

      receive do
        :go -> Spending.call(scope, id, 1, 2)
      end
    end

    defp hold_preview(parent, admin, id) do
      Repo.transact(fn ->
        cmd = %Command{
          action: "set_permanent",
          account_id: id,
          key: "spending.monthly.total",
          value: 0,
          reason: "review"
        }

        assert {:ok, _} = AccountProfiles.preview(admin, cmd)
        send(parent, :preview_ready)

        receive do
          :release -> {:ok, :released}
        after
          10_000 -> {:error, :timeout}
        end
      end)
    end
  end
end
