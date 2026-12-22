defmodule GoodBase.Payments.StatusTest do
  use ExUnit.Case, async: true

  alias GoodBase.Payments.Status

  describe "normalize/2" do
    test "maps Stripe statuses and cancel_at_period_end to normalized atoms" do
      assert Status.normalize("trialing") == :trialing
      assert Status.normalize("trialing", true) == :trialing
      assert Status.normalize("active", false) == :active
      assert Status.normalize("active", true) == :canceling
      assert Status.normalize("past_due") == :past_due
      assert Status.normalize("incomplete") == :incomplete
      assert Status.normalize("unpaid") == :unpaid
      assert Status.normalize("paused") == :paused
      assert Status.normalize("canceled") == :ended
      assert Status.normalize("incomplete_expired") == :ended
      assert Status.normalize(:active, true) == :canceling
    end

    test "raises on unknown provider status" do
      assert_raise ArgumentError, ~r/unknown subscription status/, fn ->
        Status.normalize("mystery_state")
      end
    end
  end

  describe "live?/1" do
    test "treats ended and incomplete as non-live and all other statuses as live" do
      for status <- [:trialing, :active, :canceling, :past_due, :unpaid, :paused] do
        assert Status.live?(status)
      end

      refute Status.live?(:ended)
      refute Status.live?(:incomplete)
    end
  end

  describe "access?/3" do
    test "grants access for trialing, active, and canceling; denies non-grace inactive statuses" do
      now = ~U[2026-12-22 12:00:00Z]

      for status <- [:trialing, :active, :canceling] do
        assert Status.access?(%{status: status}, now)
      end

      refute Status.access?(nil, now)

      for status <- [:incomplete, :unpaid, :paused, :ended] do
        refute Status.access?(%{status: status}, now)
      end
    end

    test "enforces exact past_due grace boundary" do
      since = ~U[2026-12-15 12:00:00Z]
      sub = %{status: :past_due, past_due_since: since}

      one_second_before = DateTime.add(since, 7 * 86_400 - 1, :second)
      exact_expiry = DateTime.add(since, 7 * 86_400, :second)

      assert Status.access?(sub, one_second_before, past_due_grace_days: 7)
      refute Status.access?(sub, exact_expiry, past_due_grace_days: 7)
      refute Status.access?(sub, since, past_due_grace_days: 0)
      refute Status.access?(%{status: :past_due, past_due_since: nil, updated_at: nil}, since)
    end
  end
end
