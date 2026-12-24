defmodule GoodBase.SetupTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.Setup
  alias GoodBase.Setup.{Result, Step}

  defmodule Fake do
    @behaviour GoodBase.Setup.Provider
    def label, do: "Fake"
    def steps(opts), do: Application.fetch_env!(:goodbase, :setup_test_fake).(opts)

    def run(_scope, step_id, params) do
      send(params["test"], {:ran, step_id})
      :ok
    end
  end

  defmodule Raises do
    @behaviour GoodBase.Setup.Provider
    def label, do: "Raises"
    def steps(_opts), do: raise("boom")
    def run(_scope, _step_id, _params), do: :ok
  end

  defmodule Sleeps do
    @behaviour GoodBase.Setup.Provider
    def label, do: "Sleeps"

    def steps(_opts) do
      Process.sleep(1_000)
      [%Step{id: "late", label: "Late", status: :done}]
    end

    def run(_scope, _step_id, _params), do: :ok
  end

  setup do
    previous = Application.get_env(:goodbase, :setup_providers)
    previous_opts = Application.get_env(:goodbase, Setup)
    Application.put_env(:goodbase, :setup_providers, fake: Fake)
    Application.put_env(:goodbase, Setup, provider_timeout: 100)
    fake([])

    on_exit(fn ->
      restore(:setup_providers, previous)
      restore(Setup, previous_opts)
      Application.delete_env(:goodbase, :setup_test_fake)
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:goodbase, key)
  defp restore(key, value), do: Application.put_env(:goodbase, key, value)

  defp fake(steps) when is_list(steps), do: fake(fn _opts -> steps end)
  defp fake(fun), do: Application.put_env(:goodbase, :setup_test_fake, fun)

  defp step(id, status, extra \\ []),
    do: struct!(Step, [id: id, label: String.upcase(id), status: status] ++ extra)

  test "a provider that raises or times out becomes one error step without stopping the report" do
    Application.put_env(:goodbase, :setup_providers,
      raises: Raises,
      sleeps: Sleeps,
      fake: Fake
    )

    fake([step("ok", :done)])

    assert [
             %{key: :raises, label: "Raises", steps: [%Step{status: :error, detail: raised}]},
             %{key: :sleeps, label: "Sleeps", steps: [%Step{status: :error, detail: slept}]},
             %{key: :fake, steps: [%Step{id: "ok", status: :done}]}
           ] = Setup.report()

    refute raised =~ "boom"
    assert raised =~ "RuntimeError"
    assert slept =~ "timed out"
  end

  test "a killed provider cannot bring down the caller" do
    fake(fn _ -> Process.exit(self(), :kill) end)
    assert [%{steps: [%Step{status: :error}]}] = Setup.report()
  end

  test "bad or repeated step data stays isolated to its provider when saving" do
    for invalid <- [[step("a", :todo), step("a", :done)], [step("a", :typo)]] do
      fake(invalid)
      assert [%{steps: [%Step{status: :error}]}] = Setup.refresh()
    end
  end

  test "the banner retains a remote provider failure until the next successful refresh" do
    fake(fn opts ->
      if opts[:remote], do: raise("failed"), else: [step("remote", :unknown)]
    end)

    Setup.refresh()
    assert [{:fake, %Step{status: :error}}] = Setup.banner_pending()
    fake([step("remote", :done)])
    Setup.refresh()
    assert [] = Setup.banner_pending()
  end

  test "a slower check cannot overwrite a newer refresh" do
    parent = self()
    Application.put_env(:goodbase, Setup, provider_timeout: 5000)

    fake(fn _ ->
      send(parent, {:checking, self()})

      receive do
        :finish -> [step("old", :todo)]
      end
    end)

    first = Task.async(&Setup.refresh/0)
    assert_receive {:checking, pid}
    fake([step("new", :done)])
    Setup.refresh()
    send(pid, :finish)
    Task.await(first)
    assert %{report: [%{steps: [%Step{id: "new"}]}]} = Setup.cached()
  end

  test "report/1 passes remote: true by default and remote: false when asked" do
    fake(fn opts -> [step("remote", if(opts[:remote], do: :done, else: :unknown))] end)

    assert [%{steps: [%Step{status: :done}]}] = Setup.report()
    assert [%{steps: [%Step{status: :unknown}]}] = Setup.report(remote: false)
  end

  test "pending/1 keeps required todo, blocked and error steps only" do
    report = [
      %{
        key: :fake,
        label: "Fake",
        steps: [
          step("done", :done),
          step("todo", :todo),
          step("blocked", :blocked),
          step("error", :error),
          step("unknown", :unknown),
          step("optional", :todo, required: false)
        ]
      }
    ]

    assert Setup.pending(report) |> Enum.map(fn {:fake, s} -> s.id end) ==
             ["todo", "blocked", "error"]
  end

  describe "run/4" do
    setup do
      fake([step("auto", :todo, action: :auto), step("manual", :todo, action: {:link, "/x"})])
      %{params: %{"test" => self()}}
    end

    test "runs an :auto step as a superadmin", %{params: params} do
      assert :ok = Setup.run(Scope.for_user(superadmin_fixture()), :fake, "auto", params)
      assert_received {:ran, "auto"}
    end

    test "refuses stale Fix it clicks after a step is complete", %{params: params} do
      fake([step("auto", :done, action: :auto)])

      assert {:error, :unknown_step} =
               Setup.run(Scope.for_user(superadmin_fixture()), :fake, "auto", params)

      refute_received {:ran, _}
    end

    test "a demoted admin cannot run a fix from a stale socket", %{params: params} do
      user = superadmin_fixture()
      scope = Scope.for_user(user)
      {:ok, _} = GoodBase.Accounts.set_superadmin(user, false)
      assert {:error, :unauthorized} = Setup.run(scope, :fake, "auto", params)
      refute_received {:ran, _}
    end

    test "the pre-fix check respects the provider timeout", %{params: params} do
      fake(fn _ ->
        receive do
          :finish -> []
        after
          500 -> [step("auto", :todo, action: :auto)]
        end
      end)

      assert {:error, _} = Setup.run(Scope.for_user(superadmin_fixture()), :fake, "auto", params)
      refute_received {:ran, _}
    end

    test "refuses a scope that isn't a superadmin", %{params: params} do
      assert {:error, :unauthorized} =
               Setup.run(Scope.for_user(user_fixture()), :fake, "auto", params)

      assert {:error, :unauthorized} = Setup.run(nil, :fake, "auto", params)
      refute_received {:ran, _}
    end

    test "refuses a step that isn't :auto, an unknown step, or an unknown provider",
         %{params: params} do
      scope = Scope.for_user(superadmin_fixture())

      assert {:error, :unknown_step} = Setup.run(scope, :fake, "manual", params)
      assert {:error, :unknown_step} = Setup.run(scope, :fake, "missing", params)
      assert {:error, :unknown_step} = Setup.run(scope, :other, "auto", params)
      refute_received {:ran, _}
    end
  end

  test "refresh/0 replaces saved rows, dropping steps and providers that stopped reporting" do
    assert %{checked_at: nil, report: []} = Setup.cached()

    fake([step("a", :todo, detail: "do a"), step("b", :done), step("c", :blocked)])
    Setup.refresh()

    Repo.insert_all(Result, [
      %{
        provider: "gone",
        step_id: "x",
        label: "X",
        position: 0,
        status: :todo,
        required: true,
        checked_at: DateTime.utc_now()
      }
    ])

    fake([step("c", :done), step("a", :done)])
    returned = Setup.refresh()

    assert [%{key: :fake, steps: [%Step{id: "c"}, %Step{id: "a"}]}] = returned

    assert %{checked_at: %DateTime{}, report: [%{key: :fake, label: "Fake", steps: steps}]} =
             Setup.cached()

    assert [
             %Step{id: "c", label: "C", status: :done},
             %Step{id: "a", label: "A", status: :done, detail: nil}
           ] = steps

    assert Repo.aggregate(Result, :count) == 2
  end

  test "banner_pending/0 uses saved status for unknown remote steps" do
    fake([step("local", :done), step("saved", :todo)])
    Setup.refresh()

    fake(fn opts ->
      refute opts[:remote]
      [step("local", :done), step("saved", :unknown), step("never", :unknown)]
    end)

    assert [{:fake, %Step{id: "saved", status: :todo}}] = Setup.banner_pending()
  end
end
