defmodule GoodBase.Spending.ProviderMatrixTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.AccountProfiles.{Assignment, Override, Profile}
  alias GoodBase.{Authorization, Spending, SpendingFixtures}
  alias GoodBase.Spending.Report
  @usd 1_000_000_000
  @limits %{"money" => 500 * @usd, "calls" => 100}

  def authorize(_, _), do: :ok
  def bound(:model, _), do: {:ok, %{"tokens" => 70}}
  def bound(n, _), do: {:ok, %{"tokens" => n}}

  def send_once(:model, limits, id) do
    {:confirmed, _, units, evidence} = SpendingFixtures.send_once(70, limits, id)
    {:confirmed, {:enrich, "tool:1:1:1"}, units, evidence}
  end

  def send_once(n, limits, id), do: SpendingFixtures.send_once(n, limits, id)

  defp operation(category) do
    SpendingFixtures.operation(category, %{
      adapter: __MODULE__,
      maximum: %{"tokens" => 100},
      price_ceiling: 100 * @usd,
      lifetime: @limits,
      lines: %{"tokens" => %{"rate" => @usd, "block" => 1, "increment" => 1, "minimum" => 0}}
    })
  end

  test "a paid product tool and three provider categories share one account, never another under the same profile" do
    profile = Repo.insert!(%Profile{key: "matrix", label: "Matrix"})

    Repo.insert!(%Override{
      profile_id: profile.id,
      key: "spending.monthly.total",
      value: %{"value" => 100 * @usd}
    })

    admin = user_scope_fixture(superadmin_fixture())
    names = ~w(agent search support enrichment)
    SpendingFixtures.install(Map.new(names, &{&1, operation(&1)}), categories: ["enrichment"])
    for key <- ["installation", "sku/tiny", "provider/recording"], do: policy(admin, key)
    {scope, ids} = payer(admin, profile, names)
    {other, other_ids} = payer(admin, profile, names)

    for {name, n} <- [{"support", 18}, {"search", 10}] do
      assert {:ok, :success, _} = Spending.call(scope, ids[name], 1, n)
      assert_received {:sent, _, _, _, false}
    end

    assert {:ok, {:enrich, effect}, _} = Spending.call(scope, ids["agent"], 1, :model)
    assert_received {:sent, _, _, _, false}
    assert {:ok, :success, _} = Spending.call(scope, ids["enrichment"], effect, 2)
    assert_received {:sent, _, _, _, false}
    assert {:existing, _} = Spending.call(scope, ids["enrichment"], "tool:1:1:1", 2)
    assert {:error, :period_limit, _} = Spending.call(scope, ids["agent"], 2, 1)
    refute_received {:sent, _, _, _, _}
    assert {:ok, :success, receipt} = Spending.call(other, other_ids["search"], 1, 2)
    assert_received {:sent, _, _, _, false}
    assert totals(admin, {:account, scope.account.id}) == {100 * @usd, 4}
    assert totals(admin, {:account, other.account.id}) == {2 * @usd, 1}
    assert totals(admin, {:profile, profile.id}) == {102 * @usd, 5}
    assert totals(admin, :installation) == {102 * @usd, 5}
    # A migrated receipt has a category but no historical profile or policy snapshot.
    Repo.query!(
      "UPDATE spending_calls SET profile_id=NULL,quote=quote-'financial' WHERE id=$1::text::uuid",
      [receipt.id]
    )

    assert {known, 4} = totals(admin, {:profile, profile.id})

    assert {:ok, %{coverage: %{unknown: %{confirmed: unknown}}, totals: totals}} =
             Report.summary(admin, :installation, %{from: Date.utc_today(), to: Date.utc_today()})

    assert known + unknown == totals.confirmed and unknown == 2 * @usd
    assert {:ok, :balanced} = Spending.verify(admin, false, "review")
  end

  defp totals(admin, target) do
    opts = %{from: Date.utc_today(), to: Date.utc_today()}
    assert {:ok, %{totals: t, by_category: rows}} = Report.summary(admin, target, opts)
    assert Enum.sum_by(rows, & &1.confirmed) == t.exposure
    assert {:ok, %{total: count}} = Report.calls(admin, target, opts)
    {t.exposure, count}
  end

  defp policy(a, key), do: assert({:ok, 1} = Spending.set_policy(a, key, 0, @limits, "test"))

  defp payer(admin, profile, names) do
    a = account_fixture()
    user = user_fixture()
    account_user_fixture(user, a, :owner)
    {:ok, scope} = Authorization.load_scope(user_scope_fixture(user), a)
    Repo.insert!(%Assignment{account_id: a.id, profile_id: profile.id})
    policy(admin, "account/" <> a.id)
    policy(admin, "principal/" <> user.id)

    ids =
      for name <- names, into: %{} do
        policy(admin, "operation/" <> a.id <> "/" <> name)
        {:ok, id} = Spending.open(scope, name, Ecto.UUID.generate())
        {name, id}
      end

    {scope, ids}
  end
end
