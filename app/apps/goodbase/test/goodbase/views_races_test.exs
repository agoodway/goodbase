defmodule GoodBase.ViewsRacesTest do
  # Real concurrent transactions, so the sandbox is switched to :auto. Not
  # async: the mode is global. Every account and user created here is
  # deleted in on_exit, which takes their views with them.
  use ExUnit.Case, async: false

  import Ecto.Query
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.Repo
  alias GoodBase.Views
  alias GoodBase.Views.SavedView

  @page "fixture"

  setup do
    Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)

    account = account_fixture()
    admin = user_fixture()
    member = user_fixture()

    # Registered after the mode's on_exit, so it runs first, while the mode is :auto.
    on_exit(fn ->
      Repo.delete_all(from a in Account, where: a.id == ^account.id)
      Repo.delete_all(from u in User, where: u.id in ^[admin.id, member.id])
    end)

    account_user_fixture(admin, account, :admin)
    account_user_fixture(member, account, :member)

    %{
      account: account,
      admin: account_scope_fixture(admin, account),
      member: account_scope_fixture(member, account)
    }
  end

  # Starts every function in its own process, then releases them together.
  defp run_simultaneously(funs) do
    test_pid = self()

    tasks =
      Enum.map(funs, fn fun ->
        Task.async(fn ->
          send(test_pid, {:ready, self()})

          receive do
            :go -> fun.()
          end
        end)
      end)

    for _task <- tasks, do: assert_receive({:ready, _pid}, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))
    Task.await_many(tasks, 10_000)
  end

  defp attrs(extra \\ %{}) do
    Map.merge(
      %{
        "name" => "View #{System.unique_integer([:positive])}",
        "filters" => %{},
        "columns" => ["name"],
        "sort" => "name.asc"
      },
      extra
    )
  end

  defp fill!(account, user_id, count) do
    now = DateTime.utc_now()

    Repo.insert_all(
      SavedView,
      for n <- 1..count do
        %{
          id: Ecto.UUID.generate(),
          account_id: account.id,
          user_id: user_id,
          page: @page,
          name: "Filled #{n}",
          position: n - 1,
          filters: %{},
          columns: ["name"],
          sort: "name.asc",
          inserted_at: now,
          updated_at: now
        }
      end
    )
  end

  defp group(account, user_id) do
    query =
      from(v in SavedView,
        where: v.account_id == ^account.id and v.page == @page,
        order_by: [asc: v.position, asc: v.id]
      )

    query =
      if user_id,
        do: where(query, [v], v.user_id == ^user_id),
        else: where(query, [v], is_nil(v.user_id))

    Repo.all(query)
  end

  defp oks(results), do: Enum.count(results, &match?({:ok, _}, &1))

  test "two concurrent personal creates at the limit less one create exactly one", ctx do
    fill!(ctx.account, ctx.member.user.id, Views.personal_limit() - 1)

    results =
      run_simultaneously([
        fn -> Views.create_view(ctx.member, @page, attrs()) end,
        fn -> Views.create_view(ctx.member, @page, attrs()) end
      ])

    assert oks(results) == 1
    assert length(group(ctx.account, ctx.member.user.id)) == Views.personal_limit()
  end

  test "two concurrent account creates at the limit less one create exactly one", ctx do
    fill!(ctx.account, nil, Views.account_limit() - 1)

    results =
      run_simultaneously([
        fn -> Views.create_view(ctx.admin, @page, attrs(%{"owner" => "account"})) end,
        fn -> Views.create_view(ctx.admin, @page, attrs(%{"owner" => "account"})) end
      ])

    assert oks(results) == 1
    assert length(group(ctx.account, nil)) == Views.account_limit()
  end

  test "concurrent creates in one group get distinct positions", ctx do
    results =
      run_simultaneously(
        for _ <- 1..5, do: fn -> Views.create_view(ctx.member, @page, attrs()) end
      )

    assert oks(results) == 5
    assert Enum.map(group(ctx.account, ctx.member.user.id), & &1.position) == [0, 1, 2, 3, 4]
  end

  test "a create racing a reorder either appends after it or makes it stale", ctx do
    views = for _ <- 1..3, do: elem(Views.create_view(ctx.member, @page, attrs()), 1)
    reversed = views |> Enum.map(& &1.id) |> Enum.reverse()

    [reorder, create] =
      run_simultaneously([
        fn -> Views.reorder_views(ctx.member, @page, :personal, reversed) end,
        fn -> Views.create_view(ctx.member, @page, attrs()) end
      ])

    assert {:ok, new} = create
    stored = group(ctx.account, ctx.member.user.id)

    case reorder do
      {:ok, _views} -> assert Enum.map(stored, & &1.id) == reversed ++ [new.id]
      {:error, :stale} -> assert Enum.map(stored, & &1.id) == Enum.map(views, & &1.id) ++ [new.id]
    end
  end

  test "a delete racing a reorder of the same group both finish, one way or the other", ctx do
    [a, b, c] = for _ <- 1..3, do: elem(Views.create_view(ctx.member, @page, attrs()), 1)

    [reorder, delete] =
      run_simultaneously([
        fn -> Views.reorder_views(ctx.member, @page, :personal, [c.id, b.id, a.id]) end,
        fn -> Views.delete_view(ctx.member, b.id) end
      ])

    assert {:ok, _deleted} = delete
    ids = Enum.map(group(ctx.account, ctx.member.user.id), & &1.id)

    case reorder do
      {:ok, _views} -> assert ids == [c.id, a.id]
      {:error, :stale} -> assert ids == [a.id, c.id]
    end
  end
end
