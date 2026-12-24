defmodule GoodBase.Setup.RecheckJobTest do
  use GoodBase.DataCase, async: false

  import ExUnit.CaptureLog
  import GoodBase.AccountsFixtures

  alias GoodBase.{Settings, Setup}
  alias GoodBase.Settings.{Cache, Catalog}
  alias GoodBase.Setup.{RecheckJob, Result, Step}

  @key "setup:recheck_interval_minutes"

  defmodule Fake do
    @behaviour GoodBase.Setup.Provider
    def label, do: "Fake"
    def steps(_opts), do: Application.fetch_env!(:goodbase, :recheck_test_steps).()
    def run(_scope, _step_id, _params), do: :ok
  end

  setup do
    providers = Application.get_env(:goodbase, :setup_providers)
    opts = Application.get_env(:goodbase, Setup)
    Application.put_env(:goodbase, :setup_providers, fake: Fake)
    Application.put_env(:goodbase, Setup, provider_timeout: 100)
    steps([])

    test_pid = self()
    handler = "recheck-job-test-#{inspect(test_pid)}"

    :telemetry.attach(
      handler,
      RecheckJob.regressed_event(),
      fn _event, measurements, metadata, _ ->
        send(test_pid, {:regressed, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      restore(:setup_providers, providers)
      restore(Setup, opts)
      Application.delete_env(:goodbase, :recheck_test_steps)
      System.delete_env("GOODBASE_SETUP_RECHECK_MINUTES")
      Cache.delete(@key)
    end)

    %{scope: user_scope_fixture()}
  end

  defp restore(key, nil), do: Application.delete_env(:goodbase, key)
  defp restore(key, value), do: Application.put_env(:goodbase, key, value)

  defp steps(list) when is_list(list), do: steps(fn -> list end)
  defp steps(fun), do: Application.put_env(:goodbase, :recheck_test_steps, fun)

  defp step(id, status), do: %Step{id: id, label: String.upcase(id), status: status}

  defp perform, do: RecheckJob.perform(%{}, %{})

  defp checked(minutes_ago) do
    at = DateTime.add(DateTime.utc_now(), -minutes_ago * 60) |> DateTime.truncate(:microsecond)
    Repo.update_all(Result, set: [checked_at: at])
  end

  test "a step that goes from done to todo emits one regressed event" do
    steps([step("a", :done), step("b", :done)])
    assert %{status: :ran, regressed: 0} = perform()
    refute_received {:regressed, _, _}

    steps([step("a", :todo), step("b", :done)])
    checked(20)

    log = capture_log(fn -> assert %{status: :ran, regressed: 1} = perform() end)

    assert_received {:regressed, %{count: 1}, %{provider: :fake, step_id: "a", status: :todo}}
    refute_received {:regressed, _, _}
    assert log =~ "fake/a regressed"
    assert [%{status: :todo}] = Repo.all(from r in Result, where: r.step_id == "a")
  end

  test "a todo step that stays todo emits nothing" do
    steps([step("a", :todo)])
    assert %{status: :ran} = perform()
    checked(20)
    assert %{status: :ran, regressed: 0} = perform()
    refute_received {:regressed, _, _}
  end

  test "a provider that times out saves an error without failing the job" do
    steps(fn ->
      Process.sleep(1_000)
      [step("a", :done)]
    end)

    assert %{status: :ran, regressed: 0} = perform()
    assert [%Result{provider: "fake", status: :error, detail: detail}] = Repo.all(Result)
    assert detail =~ "timed out"
  end

  test "an interval of 0 skips the run", %{scope: scope} do
    :ok = Settings.put(@key, "0", scope)
    steps([step("a", :done)])

    assert %{status: :skipped} = perform()
    assert Setup.cached().checked_at == nil
  end

  test "an interval of 15 skips a run 5 minutes after the last and runs 20 minutes after", %{
    scope: scope
  } do
    :ok = Settings.put(@key, "15", scope)
    steps([step("a", :done)])
    assert %{status: :ran} = perform()

    steps([step("a", :todo)])
    checked(5)
    assert %{status: :skipped} = perform()
    assert [%{status: :done}] = Repo.all(Result)

    checked(20)
    capture_log(fn -> assert %{status: :ran, regressed: 1} = perform() end)
    assert [%{status: :todo}] = Repo.all(Result)
  end

  test "with no providers configured the job does nothing" do
    Application.put_env(:goodbase, :setup_providers, [])

    Repo.insert!(%Result{
      provider: "gone",
      step_id: "x",
      label: "X",
      status: :todo,
      position: 0,
      required: true,
      checked_at: DateTime.utc_now()
    })

    assert %{status: :skipped} = perform()
    assert [%Result{provider: "gone"}] = Repo.all(Result)
  end

  test "GOODBASE_SETUP_RECHECK_MINUTES locks the interval", %{scope: scope} do
    assert :ok = Settings.put(@key, "30", scope)

    Application.put_env(:goodbase, Setup, provider_timeout: 100, recheck_interval_minutes: 0)
    System.put_env("GOODBASE_SETUP_RECHECK_MINUTES", "0")
    setting = Catalog.fetch!(@key)

    assert Settings.locked?(setting)
    assert Settings.origin(setting) == :env
    assert Settings.get(@key) == 0
    assert {:error, :locked} = Settings.put(@key, "15", scope)

    steps([step("a", :done)])
    assert %{status: :skipped} = perform()
  end
end
