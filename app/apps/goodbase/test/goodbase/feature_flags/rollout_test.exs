defmodule GoodBase.FeatureFlags.RolloutTest do
  use ExUnit.Case, async: true

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.FeatureFlags.Rollout

  describe "score/3" do
    test "is deterministic, bounded in 0..9999, flag-independent, and entity-type-separated" do
      id = Ecto.UUID.generate()

      s1 = Rollout.score("checkout_v2", :account, id)
      s2 = Rollout.score("checkout_v2", :account, id)

      assert s1 == s2
      assert s1 in 0..9_999

      ids = for _ <- 1..50, do: Ecto.UUID.generate()

      assert Enum.map(ids, &Rollout.score("flag_a", :account, &1)) !=
               Enum.map(ids, &Rollout.score("flag_b", :account, &1))

      assert Enum.map(ids, &Rollout.score("flag_a", :account, &1)) !=
               Enum.map(ids, &Rollout.score("flag_a", :user, &1))
    end

    test "distributes uniformly across 10,000 synthetic UUIDs" do
      scores =
        for _ <- 1..10_000, do: Rollout.score("uniformity_check", :account, Ecto.UUID.generate())

      for {bp, expected} <- [{1_000, 1_000}, {2_500, 2_500}, {5_000, 5_000}] do
        count = Enum.count(scores, &(&1 < bp))
        assert_in_delta count, expected, 200
      end
    end
  end

  describe "evaluate/4" do
    test "is strictly monotonic as basis points increase" do
      accounts = for _ <- 1..1_000, do: %Account{id: Ecto.UUID.generate()}

      included_at = fn bp ->
        accounts
        |> Enum.filter(fn account ->
          match?(
            {:ok, true, _},
            Rollout.evaluate("ramp", :accounts, bp, %Scope{account: account})
          )
        end)
        |> Enum.map(& &1.id)
        |> MapSet.new()
      end

      at_10 = included_at.(1_000)
      at_25 = included_at.(2_500)
      at_50 = included_at.(5_000)

      assert MapSet.subset?(at_10, at_25)
      assert MapSet.subset?(at_25, at_50)
      assert MapSet.size(at_10) > 0
      assert MapSet.size(at_50) > MapSet.size(at_25)
    end

    test "returns :none when rollout is :none or required entity is missing" do
      account = %Account{id: Ecto.UUID.generate()}
      user = %User{id: Ecto.UUID.generate()}

      assert Rollout.evaluate("f", :none, nil, %Scope{account: account, user: user}) == :none
      assert Rollout.evaluate("f", :accounts, 5_000, nil) == :none
      assert Rollout.evaluate("f", :accounts, 5_000, %Scope{user: user}) == :none
      assert Rollout.evaluate("f", :users, 5_000, nil) == :none
      assert Rollout.evaluate("f", :users, 5_000, %Scope{account: account}) == :none
    end

    test "evaluates :accounts, :users, and :time (even with nil scope)" do
      account_id =
        Stream.repeatedly(&Ecto.UUID.generate/0)
        |> Enum.find(&(Rollout.score("f", :account, &1) in 1..9_998))

      account = %Account{id: account_id}
      user = %User{id: Ecto.UUID.generate()}
      acct_score = Rollout.score("f", :account, account.id)
      user_score = Rollout.score("f", :user, user.id)

      assert acct_score in 1..9_998

      include_bp = acct_score + 1

      assert {:ok, true, {:rollout, :accounts, ^include_bp, score: ^acct_score}} =
               Rollout.evaluate("f", :accounts, include_bp, %Scope{account: account})

      assert {:ok, false, {:rollout_excluded, :accounts, ^acct_score, score: ^acct_score}} =
               Rollout.evaluate("f", :accounts, acct_score, %Scope{account: account})

      assert {:ok, enabled?, {tag, :users, 5_000, score: ^user_score}} =
               Rollout.evaluate("f", :users, 5_000, %Scope{user: user})

      assert enabled? == user_score < 5_000
      assert tag == if(enabled?, do: :rollout, else: :rollout_excluded)

      assert {:ok, time_enabled?, {time_tag, :time, 5_000}} =
               Rollout.evaluate("f", :time, 5_000, nil)

      assert is_boolean(time_enabled?)
      assert time_tag == if(time_enabled?, do: :rollout, else: :rollout_excluded)
    end
  end

  describe "parse_percentage/1 and format_percentage/1" do
    test "parses valid percentages and rejects out-of-range or malformed inputs" do
      assert Rollout.parse_percentage("0.01") == {:ok, 1}
      assert Rollout.parse_percentage("0.5") == {:ok, 50}
      assert Rollout.parse_percentage("25") == {:ok, 2_500}
      assert Rollout.parse_percentage("25%") == {:ok, 2_500}
      assert Rollout.parse_percentage("12.345") == {:ok, 1_235}
      assert Rollout.parse_percentage("99.99") == {:ok, 9_999}
      assert Rollout.parse_percentage(10) == {:ok, 1_000}
      assert Rollout.parse_percentage(12.5) == {:ok, 1_250}

      for bad <- ["0", "100", "-1", "100.5", "0.001", "abc", "", nil] do
        assert {:error, _} = Rollout.parse_percentage(bad),
               "expected #{inspect(bad)} to be rejected"
      end
    end

    test "formats basis points concisely" do
      assert Rollout.format_percentage(1) == "0.01%"
      assert Rollout.format_percentage(50) == "0.5%"
      assert Rollout.format_percentage(125) == "1.25%"
      assert Rollout.format_percentage(2_500) == "25%"
      assert Rollout.format_percentage(9_999) == "99.99%"
      assert Rollout.format_score(0) == "0.00%"
      assert Rollout.format_score(1_423) == "14.23%"
    end
  end
end
