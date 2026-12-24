defmodule Mix.Tasks.Goodbase.SetupTest do
  use GoodBase.DataCase, async: false

  import ExUnit.CaptureIO
  import GoodBase.AccountsFixtures

  alias GoodBase.Setup.{Result, Step}
  alias Mix.Tasks.Goodbase.Setup, as: Task

  # Steps come from a map in app env, so `run/3` changes what the next
  # `steps/1` returns, as a real provider's fix changes live state.
  defmodule Fake do
    @behaviour GoodBase.Setup.Provider
    def label, do: "Fake"

    def steps(_opts) do
      if Application.get_env(:goodbase, :setup_task_test_crash), do: raise("endpoint not started")

      for {id, {status, extra}} <- Enum.sort(state()),
          do:
            struct!(
              Step,
              [id: id, label: "Step #{id}", status: status] ++
                Keyword.take(extra, [:action, :detail, :required])
            )
    end

    def run(_scope, step_id, _params) do
      {_, extra} = state()[step_id]

      cond do
        extra[:fails] -> {:error, :stripe_down}
        extra[:sensitive] -> {:error, %{body: "sk_test_private"}}
        extra[:exits] -> exit(:noproc)
        true -> fix(step_id, extra)
      end
    end

    defp fix(step_id, extra) do
      Enum.each(Keyword.get(extra, :unlocks, []), &put(&1, {:todo, action: :auto}))
      if extra[:then_crash], do: Application.put_env(:goodbase, :setup_task_test_crash, true)
      put(step_id, {:done, []})
    end

    def state, do: Application.get_env(:goodbase, :setup_task_test_state, %{})

    def put(id, value),
      do: Application.put_env(:goodbase, :setup_task_test_state, Map.put(state(), id, value))
  end

  defmodule Other do
    @behaviour GoodBase.Setup.Provider
    def label, do: "Other"

    def steps(_opts),
      do: [%Step{id: "manual", label: "Manual", status: :blocked, detail: "Set FOO"}]

    def run(_scope, _step_id, _params), do: :ok
  end

  defmodule Noisy do
    @behaviour GoodBase.Setup.Provider
    require Logger
    def label, do: "Noisy"

    def steps(_opts) do
      Logger.warning("noisy provider log")
      [%Step{id: "n", label: "Noisy step", status: :done}]
    end

    def run(_scope, _step_id, _params), do: :ok
  end

  setup do
    previous = Application.get_env(:goodbase, :setup_providers)
    strict = System.get_env("GOODBASE_SETUP_STRICT")
    level = Logger.level()
    Application.put_env(:goodbase, :setup_providers, fake: Fake)
    System.delete_env("GOODBASE_SETUP_STRICT")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:goodbase, :setup_providers, previous),
        else: Application.delete_env(:goodbase, :setup_providers)

      if strict, do: System.put_env("GOODBASE_SETUP_STRICT", strict)
      Logger.configure(level: level)
      Application.delete_env(:goodbase, :setup_task_test_state)
      Application.delete_env(:goodbase, :setup_task_test_crash)
    end)

    %{admin: superadmin_fixture()}
  end

  defp steps(map), do: Application.put_env(:goodbase, :setup_task_test_state, map)

  defp run_task(args) do
    output =
      capture_io(fn ->
        code =
          try do
            Task.run(args)
            0
          catch
            :exit, {:shutdown, code} -> code
          end

        send(self(), {:code, code})
      end)

    assert_received {:code, code}
    {code, output}
  end

  defp json(args) do
    {code, output} = run_task(["--json" | args])
    {code, output |> String.split("\n", trim: true) |> List.last() |> JSON.decode!()}
  end

  describe "--check" do
    test "exits 0 with pending steps unless GOODBASE_SETUP_STRICT=1", %{admin: admin} do
      steps(%{"a" => {:todo, action: :auto}})

      assert {0, output} = run_task(["--check", "--as", admin.email])
      assert output =~ "[todo]    Step a"
      assert output =~ "1 required setup step needs attention."
      assert Fake.state()["a"] == {:todo, action: :auto}

      System.put_env("GOODBASE_SETUP_STRICT", "1")
      assert {1, _output} = run_task(["--check"])
      assert Fake.state()["a"] == {:todo, action: :auto}
    end

    test "exits 0 under strict mode when only optional or unknown steps remain" do
      System.put_env("GOODBASE_SETUP_STRICT", "1")

      steps(%{
        "a" => {:done, []},
        "b" => {:todo, required: false},
        "c" => {:unknown, []}
      })

      assert {0, output} = run_task(["--check"])
      assert output =~ "Step b (optional)"
      assert output =~ "Setup is complete."
    end

    test "saves the results the banner reads" do
      steps(%{"a" => {:todo, []}})
      assert {0, _} = run_task(["--check"])
      assert [%Result{provider: "fake", step_id: "a", status: :todo}] = Repo.all(Result)
    end
  end

  describe "fixes" do
    test "run every pending :auto step, including one an earlier fix unlocked", %{admin: admin} do
      steps(%{
        "a" => {:todo, action: :auto, unlocks: ["b"]},
        "b" => {:blocked, detail: "Needs a"},
        "c" => {:done, []}
      })

      assert {0, %{"fixes" => fixes, "pending" => [], "providers" => [provider]}} =
               json(["--as", admin.email])

      assert [
               %{"provider" => "fake", "step" => "a", "ok" => true, "error" => nil},
               %{"provider" => "fake", "step" => "b", "ok" => true, "error" => nil}
             ] = fixes

      assert Enum.all?(provider["steps"], &(&1["status"] == "done"))
    end

    test "exit 1 when a fix fails, and still run the others", %{admin: admin} do
      steps(%{"a" => {:todo, action: :auto, fails: true}, "b" => {:todo, action: :auto}})

      assert {1, output} = run_task(["--as", admin.email])
      assert output =~ "Fix failed for fake/a: stripe_down"
      assert output =~ "Fixed fake/b"
    end

    test "exit 1 when a check crashes after a fix, though no fix failed", %{admin: admin} do
      steps(%{"a" => {:todo, action: :auto, then_crash: true}})

      assert {1, %{"fixes" => [%{"step" => "a", "ok" => true}], "providers" => [provider]}} =
               json(["--as", admin.email])

      assert [%{"id" => "provider", "status" => "error", "detail" => detail}] = provider["steps"]
      assert detail =~ "RuntimeError"
      refute detail =~ "endpoint not started"

      assert {0, _} = run_task(["--check"])
    end

    test "a fix that exits instead of raising is a failed fix", %{admin: admin} do
      steps(%{"a" => {:todo, action: :auto, exits: true}})

      assert {1, output} = run_task(["--as", admin.email])
      assert output =~ "Fix failed for fake/a: provider_failed"
    end

    test "a provider error payload is not printed", %{admin: admin} do
      steps(%{"a" => {:todo, action: :auto, sensitive: true}})
      assert {1, output} = run_task(["--as", admin.email, "--json"])
      refute output =~ "sk_test_private"
    end

    test "pending steps without an :auto action exit 0, even under strict mode", %{admin: admin} do
      System.put_env("GOODBASE_SETUP_STRICT", "1")
      steps(%{"a" => {:blocked, detail: "Set STRIPE_SECRET_KEY"}})

      assert {0, output} = run_task(["--as", admin.email])
      assert output =~ "[blocked] Step a: Set STRIPE_SECRET_KEY"
    end

    test "refuse a user who is not a superadmin without checking anything" do
      steps(%{"a" => {:todo, action: :auto}})
      user = user_fixture()

      assert {1, %{"error" => error, "providers" => [], "fixes" => []}} =
               json(["--as", user.email])

      assert error == "#{user.email} is not a superadmin"
      assert {1, _} = run_task(["--as", "nobody@example.com"])
      assert Fake.state()["a"] == {:todo, action: :auto}
      assert Repo.all(Result) == []
    end

    test "fail as unauthorized without --as" do
      steps(%{"a" => {:todo, action: :auto}})

      assert {1, output} = run_task([])
      assert output =~ "Fix failed for fake/a: unauthorized"
      assert output =~ "Pass --as EMAIL"
      assert Fake.state()["a"] == {:todo, action: :auto}
    end
  end

  describe "--only" do
    test "limits the report and fixes to one provider", %{admin: admin} do
      Application.put_env(:goodbase, :setup_providers, fake: Fake, other: Other)
      steps(%{"a" => {:todo, action: :auto}})

      assert {0, %{"providers" => [%{"key" => "other"}], "fixes" => []} = result} =
               json(["--only", "other", "--as", admin.email])

      assert result["pending"] == [%{"provider" => "other", "step" => "manual"}]
      assert Fake.state()["a"] == {:todo, action: :auto}
    end

    test "fails on a provider that is not configured" do
      assert {1, output} = run_task(["--check", "--only", "nope"])
      assert output =~ "unknown setup provider nope (configured: fake)"
    end
  end

  test "--json prints only one JSON line on stdout and sends logs to stderr" do
    Application.put_env(:goodbase, :setup_providers, noisy: Noisy)
    parent = self()

    stderr =
      capture_io(:standard_error, fn ->
        # The default log handler writes stdout through :user, IO.puts
        # through the group leader; together they are the process's stdout.
        logged =
          capture_io(:user, fn -> send(parent, {:run, run_task(["--json", "--check"])}) end)

        send(parent, {:logged, logged})
      end)

    assert_received {:run, {0, printed}}
    assert_received {:logged, logged}
    assert [line] = String.split(logged <> printed, "\n", trim: true)
    assert %{"providers" => [%{"key" => "noisy"}]} = JSON.decode!(line)
    assert stderr =~ "noisy provider log"
    assert {:ok, %{config: %{type: :standard_io}}} = :logger.get_handler_config(:default)
  end

  test "--json prints every documented key" do
    steps(%{"a" => {:todo, action: {:link, "/admin/x"}, detail: "Go"}})

    assert {0, result} = json(["--check"])

    assert result == %{
             "version" => 1,
             "mode" => "check",
             "strict" => false,
             "error" => nil,
             "providers" => [
               %{
                 "key" => "fake",
                 "label" => "Fake",
                 "steps" => [
                   %{
                     "id" => "a",
                     "label" => "Step a",
                     "status" => "todo",
                     "required" => true,
                     "detail" => "Go",
                     "action" => "link",
                     "link" => "/admin/x"
                   }
                 ]
               }
             ],
             "pending" => [%{"provider" => "fake", "step" => "a"}],
             "fixes" => []
           }
  end
end
