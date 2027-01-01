defmodule GoodBaseWeb.Features.MembersTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.{Accounts, Authorization, Features}
  alias GoodBase.Features.Catalog

  setup :register_and_log_in_user

  setup %{user: user} do
    account = account_fixture()
    %{account: account, membership: account_user_fixture(user, account, :admin)}
  end

  test "boot publishes the members units and observes their operations" do
    for {unit, operation} <- [
          {"members.add", "members.invite"},
          {"members.remove", "members.remove"}
        ] do
      assert {:ok, %{source: source}} = Catalog.fetch_unit(Features.catalog(), unit)
      assert source =~ "GoodBaseWeb.Features.Members"
      assert {:ok, _slot} = Features.slot(operation, 1)
    end
  end

  test "members.add's entry point is the page event that runs members.invite", c do
    assert {:ok, %{entrypoints: [{module, event}] = declared}} =
             Catalog.fetch_unit(Features.catalog(), "members.add")

    assert declared == [{GoodBaseWeb.AccountUserFormComponent, "save"}]
    ref = make_ref()

    :ok =
      :telemetry.attach_many(
        ref,
        [[:phoenix, :live_component, :handle_event, :start], [:goodbase, :operation, :start]],
        &__MODULE__.page_event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    {:ok, view, _html} = live(c.conn, "/dashboard/accounts/#{c.account.slug}/users/new")
    add(view, unique_user_email())
    assert_received {:operation, "members.invite", ^module, ^event}
  end

  # Both run in the LiveView process: the page event starts, then its operation.
  def page_event([_, :live_component, _, :start], _, meta, _),
    do: Process.put(__MODULE__, {meta.component, meta.event})

  def page_event([_, :operation, :start], _, %{name: name}, test) do
    {component, event} = Process.get(__MODULE__, {nil, nil})
    send(test, {:operation, name, component, event})
  end

  describe "members.add" do
    @describetag unit: "members.add"

    setup %{conn: conn, account: account} do
      {:ok, view, _html} = live(conn, "/dashboard/accounts/#{account.slug}/users/new")
      %{view: view}
    end

    @tag outcome: :success
    test "the page adds the person", %{view: view, account: account} = ctx do
      email = unique_user_email()
      run_unit(ctx, [max_queries: 66], fn -> add(view, email) end)
      assert email in emails(account)
    end

    @tag outcome: :invalid
    test "a bad email adds nobody", %{view: view, account: account} = ctx do
      before = emails(account)
      run_unit(ctx, [max_queries: 12], fn -> add(view, "not an email") end)
      assert emails(account) == before
    end

    # No page: the same shape serves an API route or a job.
    @tag outcome: :rejected
    test "someone without the permission adds nobody", %{account: account} = ctx do
      scope = viewer_scope(account)
      before = emails(account)

      run_unit(ctx, [max_queries: 9], fn ->
        assert {:error, :unauthorized} =
                 Accounts.invite_user_to_account(scope, unique_user_email(), [])
      end)

      assert emails(account) == before
    end
  end

  describe "members.remove" do
    @describetag unit: "members.remove"

    setup %{account: account} do
      other = user_fixture()
      %{other: other, other_membership: account_user_fixture(other, account, :member)}
    end

    @tag outcome: :success
    test "the page removes the person", %{conn: conn, account: account, other: other} = ctx do
      {:ok, view, _html} = live(conn, "/dashboard/accounts/#{account.slug}/users")
      view |> element("#remove-#{ctx.other_membership.id}") |> render_click()

      run_unit(ctx, [max_queries: 50], fn ->
        view |> element("#confirm-remove-user-confirm") |> render_click()
        render(view)
      end)

      refute other.email in emails(account)
    end

    @tag outcome: :invalid
    test "removing yourself removes nobody", %{account: account, user: user} = ctx do
      scope = account_scope_fixture(user, account)
      before = emails(account)

      run_unit(ctx, [max_queries: 12], fn ->
        assert {:error, :self} = Accounts.delete_account_member(scope, ctx.membership.id)
      end)

      assert emails(account) == before
    end

    @tag outcome: :rejected
    test "someone without the permission removes nobody", %{account: account} = ctx do
      scope = viewer_scope(account)
      before = emails(account)

      run_unit(ctx, [max_queries: 9], fn ->
        assert {:error, :unauthorized} =
                 Accounts.delete_account_member(scope, ctx.other_membership.id)
      end)

      assert emails(account) == before
    end
  end

  defp add(view, email) do
    view |> form("#account-user-form", %{"email" => email}) |> render_submit()
    render(view)
  end

  defp viewer_scope(account) do
    user = user_fixture()
    role = role_fixture(account, %{permissions: ["members:view"]})
    :ok = Authorization.assign_initial_roles(account_user_fixture(user, account, nil), [role])
    account_scope_fixture(user, account)
  end

  defp emails(account),
    do: account.id |> Accounts.list_account_members() |> Enum.map(& &1.user.email) |> Enum.sort()
end
