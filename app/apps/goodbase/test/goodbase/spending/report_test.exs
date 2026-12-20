defmodule GoodBase.Spending.ReportTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.Spending.{Money, Report}
  alias GoodBase.Usage.Window

  test "exact USD and bounded input" do
    assert Money.format(1) == "$0.000000001"
    assert Money.format(9_007_199_254_740_991) == "$9,007,199.254740991"
    assert Money.format(0) == "$0.00"
    assert Money.parse("9007199.254740991") == {:ok, 9_007_199_254_740_991}
    assert Money.parse("0.000000001") == {:ok, 1}

    for bad <- ["-0", "1e3", "0.0000000001", " 1", "2\n", "9007199.254740992", nil],
        do: assert(Money.parse(bad) == :error)
  end

  test "only active windows of the requested meter and period are combined" do
    admin = user_scope_fixture(superadmin_fixture())
    at = ~U[2025-04-01 00:00:00.000000Z]

    for period <- [at, ~U[2025-03-01 00:00:00.000000Z]] do
      Repo.insert!(%Window{
        account_id: account_fixture().id,
        key: "usage.api",
        period: period,
        current: 3,
        reserved: 1
      })
    end

    assert {:ok, %{as_of: ^at, items: [%{key: "usage.api", current: 3, reserved: 1}]}} =
             Report.usage_windows(admin, :installation, at)
  end

  test "invalid range, filter and page bounds are rejected" do
    admin = user_scope_fixture(superadmin_fixture())
    opts = %{from: ~D[2025-01-01], to: ~D[2025-02-01]}
    assert {:error, :invalid} = Report.summary(admin, :installation, opts)

    for bad <- [%{page_size: 101}, %{page: 0}, %{category: " "}, %{state: "lost"}] do
      assert {:error, :invalid} =
               Report.calls(admin, :installation, Map.merge(%{opts | to: opts.from}, bad))
    end
  end
end
