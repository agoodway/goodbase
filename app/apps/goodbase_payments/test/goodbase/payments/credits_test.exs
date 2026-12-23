defmodule GoodBase.Payments.CreditsTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures

  alias GoodBase.{Accounts, Payments, Repo, TestEnv}
  alias GoodBase.Notifications.Notification
  alias GoodBase.Payments.{Catalog, CreditBalance, Credits, CreditTransaction}

  @credits_config [
    free_plan: "free",
    default_currency: "usd",
    currencies: ["usd", "eur"],
    plans: [
      free: [profile: "standard"]
    ],
    products: [
      pack_500: [
        name: "500 Credits",
        price: "credits_500",
        credits: 500,
        bonus_credits: 50
      ],
      addon_audit: [
        name: "Security Audit",
        price: "addon_audit_once"
      ]
    ],
    credits: [
      low_balance_threshold: 100
    ]
  ]

  setup do
    TestEnv.put_env_on_exit(:goodbase_payments, GoodBase.Payments, @credits_config)
    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Credit Co"}, owner)
    {:ok, owner: owner, account: account}
  end

  describe "catalog products and credits config validation" do
    test "validates credit packs, plain one-time products, and low-balance threshold" do
      assert :ok == Catalog.validate!(@credits_config)
      assert Catalog.low_credit_threshold(@credits_config) == 100
      assert Enum.map(Catalog.products(@credits_config), & &1.key) == ["pack_500", "addon_audit"]
      assert Enum.map(Catalog.credit_packs(@credits_config), & &1.key) == ["pack_500"]
      assert {:ok, pack} = Catalog.fetch_product(:pack_500, @credits_config)
      assert Catalog.Product.total_credits(pack) == 550
      assert "credits_500" in Catalog.lookup_keys(@credits_config)
      assert "addon_audit_once" in Catalog.lookup_keys(@credits_config)
    end

    test "rejects bonus_credits without credits, duplicate lookup keys, and invalid thresholds" do
      bad_bonus =
        Keyword.put(@credits_config, :products, bad: [price: "p_1", bonus_credits: 50])

      assert_raise ArgumentError, ~r/bonus_credits requires :credits/, fn ->
        Catalog.validate!(bad_bonus)
      end

      dup_key =
        @credits_config
        |> Keyword.put(:plans, free: [profile: "standard", prices: [base: "shared_key"]])
        |> Keyword.put(:products, pack: [price: "shared_key", credits: 100])

      assert_raise ArgumentError, ~r/duplicate Stripe lookup key/, fn ->
        Catalog.validate!(dup_key)
      end

      bad_threshold = Keyword.put(@credits_config, :credits, low_balance_threshold: -1)

      assert_raise ArgumentError, ~r/low_balance_threshold/, fn ->
        Catalog.validate!(bad_threshold)
      end
    end
  end

  describe "credit ledger operations and invariants" do
    test "grants, consumes, and adjusts credits while preserving balance == SUM(amount)",
         %{account: account} do
      assert Payments.credit_balance(account.id) == 0

      assert {:ok, %{balance: 300, idempotent?: false, transaction: grant_tx}} =
               Credits.grant(account.id, 300, "grant:welcome", description: "Welcome credits")

      assert grant_tx.kind == :grant
      assert grant_tx.amount == 300
      assert grant_tx.balance_after == 300

      assert {:ok, %{balance: 180, idempotent?: false, transaction: consume_tx}} =
               Payments.consume_credits(account.id, 120, "export:job_1",
                 description: "Bulk export"
               )

      assert consume_tx.kind == :consume
      assert consume_tx.amount == -120
      assert consume_tx.balance_after == 180

      assert {:ok, %{balance: 155, idempotent?: false}} =
               Credits.adjust(account.id, -25, "adj:fix_1",
                 kind: :adjustment,
                 description: "Manual correction"
               )

      assert Payments.credit_balance(account.id) == 155

      ledger_sum =
        from(t in CreditTransaction,
          where: t.account_id == ^account.id,
          select: sum(t.amount)
        )
        |> Repo.one()
        |> Decimal.to_integer()

      bal_row = Repo.get_by!(CreditBalance, account_id: account.id)
      assert ledger_sum == 155
      assert bal_row.balance == ledger_sum
      assert bal_row.lifetime_granted == 300
      assert bal_row.lifetime_consumed == 120
    end

    test "enforces insufficient_credits and makes consume/grant/adjust idempotent on replay",
         %{account: account} do
      assert {:error, :insufficient_credits} = Credits.consume(account.id, 10, "c:empty")

      assert {:ok, %{balance: 100, idempotent?: false}} =
               Credits.grant(account.id, 100, "g:1")

      assert {:ok, %{balance: 100, idempotent?: true}} =
               Credits.grant(account.id, 100, "g:1")

      assert {:ok, %{balance: 20, idempotent?: false}} =
               Credits.consume(account.id, 80, "c:1")

      # Even though current balance (20) < 80, replaying the same key returns idempotent success.
      assert {:ok, %{balance: 20, idempotent?: true}} =
               Credits.consume(account.id, 80, "c:1")

      assert {:error, :insufficient_credits} = Credits.consume(account.id, 21, "c:2")
      assert Credits.balance(account.id) == 20

      # Refund adjustment can drive balance negative without losing accounting truth;
      # subsequent consumption is blocked until topped up.
      assert {:ok, %{balance: -30, idempotent?: false}} =
               Credits.adjust(account.id, -50, "ref:1", kind: :refund)

      assert {:ok, %{balance: -30, idempotent?: true}} =
               Credits.adjust(account.id, -50, "ref:1", kind: :refund)

      assert {:error, :insufficient_credits} = Credits.consume(account.id, 1, "c:while_neg")
    end

    test "notifies billing:view members once when balance crosses below low_balance_threshold",
         %{account: account, owner: owner} do
      member = user_fixture()
      account_user_fixture(member, account, :member)

      assert {:ok, %{balance: 150}} = Credits.grant(account.id, 150, "g:threshold")

      # 150 -> 100 does not cross below 100.
      assert {:ok, %{balance: 100}} = Credits.consume(account.id, 50, "c:above")

      assert Repo.all(
               from(n in Notification,
                 where: n.account_id == ^account.id and n.kind == "payments:low_credits"
               )
             ) == []

      # 100 -> 80 crosses below 100 and triggers one notification to owner (not regular member).
      assert {:ok, %{balance: 80}} = Credits.consume(account.id, 20, "c:cross")

      notices =
        Repo.all(
          from(n in Notification,
            where: n.account_id == ^account.id and n.kind == "payments:low_credits"
          )
        )

      assert length(notices) == 1
      assert hd(notices).user_id == owner.id
      assert hd(notices).params["balance"] == 80
      assert hd(notices).params["threshold"] == 100

      # 80 -> 40 stays below threshold and must not send a duplicate notification.
      assert {:ok, %{balance: 40}} = Credits.consume(account.id, 40, "c:still_low")

      assert Repo.aggregate(
               from(n in Notification,
                 where: n.account_id == ^account.id and n.kind == "payments:low_credits"
               ),
               :count
             ) == 1
    end
  end
end
