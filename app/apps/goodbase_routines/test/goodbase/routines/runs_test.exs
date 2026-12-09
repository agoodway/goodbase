defmodule GoodBase.Routines.RunsTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Routines.Runs
  alias GoodBase.RoutinesFixtures.OneStepFlow
  alias PgFlow.Worker.Bootstrap

  @slug "routines_one_step"

  setup do
    # A worker compiles the flow at boot; tests have none.
    {:ok, _} = Bootstrap.prepare(GoodBase.Repo, OneStepFlow.__pgflow_definition__())
    %{a: owner_scope(), b: owner_scope()}
  end

  defp owner_scope do
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    account_scope_fixture(user, account)
  end

  test "a run belongs to the account that started it", %{a: a, b: b} do
    {:ok, run_id} = Runs.start_flow(OneStepFlow, %{"x" => 1}, a)

    assert {:ok, %{run_id: ^run_id}} = Runs.fetch(a, run_id)
    assert {:error, :not_found} = Runs.fetch(b, run_id)
    assert [%{run_id: ^run_id}] = Runs.list(a, flow_slugs: [@slug])
    assert [] = Runs.list(b, flow_slugs: [@slug])
  end

  test "a run started with no caller is visible to no account", %{a: a} do
    {:ok, run_id} = Runs.start_flow(OneStepFlow, %{}, nil)

    assert {:error, :not_found} = Runs.fetch(a, run_id)
    assert [] = Runs.list(a, flow_slugs: [@slug])
  end

  test "an action context and an agent's signal subject carry the owner", %{a: a, b: b} do
    {:ok, from_action} = Runs.start_flow(OneStepFlow, %{}, Runs.action_context(a))
    signal_context = %{signal: %{subject: Runs.signal_subject(a)}}
    {:ok, from_agent} = Runs.start_flow(OneStepFlow, %{}, signal_context)

    assert Runs.signal_subject(a) == "accounts/#{a.account.id}/users/#{a.user.id}"
    assert {:ok, _} = Runs.fetch(a, from_action)
    assert {:ok, _} = Runs.fetch(a, from_agent)
    assert {:error, :not_found} = Runs.fetch(b, from_agent)
  end

  test "a malformed subject starts an unowned run, and a bad id is not found", %{a: a} do
    context = %{signal: %{subject: "accounts/not-a-uuid"}}
    {:ok, run_id} = Runs.start_flow(OneStepFlow, %{}, context)

    assert {:error, :not_found} = Runs.fetch(a, run_id)
    assert {:error, :not_found} = Runs.fetch(a, "not-a-uuid")
  end

  test "agent instance ids differ by account", %{a: a, b: b} do
    refute Runs.agent_instance_id(a, "greeter") == Runs.agent_instance_id(b, "greeter")
  end

  test "Release finds this app's migrations after goodbase's" do
    goodbase = Path.join(:code.priv_dir(:goodbase), "repo/migrations")
    routines = Path.join(:code.priv_dir(:goodbase_routines), "repo/migrations")

    assert [^goodbase | rest] = GoodBase.Release.migration_paths(GoodBase.Repo)
    assert routines in rest
  end
end
