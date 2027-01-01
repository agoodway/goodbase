defmodule GoodBaseWeb.QueryBudgetLiveTest do
  # The extra-query case swaps a global lifecycle hook.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.QueryBudget
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts

  # The invitation save in AccountUserFormComponent and the list reload after
  # the patch, all run in the LiveView process.
  @save_budget 62

  defmodule OneMoreQuery do
    use GoodBase.Accounts.Lifecycle

    def before_invite_member(_, _, _) do
      GoodBase.Repo.exists?(GoodBase.Accounts.User)
      :ok
    end
  end

  setup :register_and_log_in_user

  setup %{conn: conn, user: user} do
    account = account_fixture()
    account_user_fixture(user, account, :admin)
    {:ok, view, _html} = live(conn, "/dashboard/accounts/#{account.slug}/users/new")
    %{account: account, view: view, invited: user_fixture()}
  end

  defp save(view, invited) do
    view |> form("#account-user-form", %{"email" => invited.email}) |> render_submit()
    # Waits for the messages the LiveView sent itself while saving.
    render(view)
  end

  test "counts the queries the LiveView runs for the save", %{view: view} = ctx do
    html = assert_query_budget(@save_budget, fn -> save(view, ctx.invited) end)

    assert html =~ ctx.invited.email

    assert Enum.any?(
             Accounts.list_account_members(ctx.account.id),
             &(&1.user_id == ctx.invited.id)
           )
  end

  test "one extra query in the LiveView pushes the save over budget", %{view: view} = ctx do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_lifecycle_hooks, budget: OneMoreQuery)

    error =
      assert_raise ExUnit.AssertionError, fn ->
        assert_query_budget(@save_budget, fn -> save(view, ctx.invited) end)
      end

    assert error.message =~ "expected at most #{@save_budget} queries, got #{@save_budget + 1}:"
    assert error.message =~ "  insert account_users\n"
    refute error.message =~ ctx.invited.email
  end
end
