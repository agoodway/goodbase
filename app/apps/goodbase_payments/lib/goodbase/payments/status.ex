defmodule GoodBase.Payments.Status do
  @moduledoc """
  Normalizes provider subscription statuses and decides paid-plan access.

  Every entitlement, profile assignment, and UI badge reads these normalized
  statuses rather than provider-specific strings.
  """

  @statuses [
    :trialing,
    :active,
    :canceling,
    :past_due,
    :incomplete,
    :unpaid,
    :paused,
    :ended
  ]

  @type t ::
          :trialing
          | :active
          | :canceling
          | :past_due
          | :incomplete
          | :unpaid
          | :paused
          | :ended

  @doc "Returns all normalized subscription statuses."
  @spec statuses() :: [t()]
  def statuses, do: @statuses

  @doc """
  Maps a Stripe subscription status string and `cancel_at_period_end` flag to a
  normalized `GoodBase.Payments.Status` atom.
  """
  @spec normalize(String.t() | atom(), boolean()) :: t()
  def normalize(status, cancel_at_period_end \\ false)

  def normalize(status, cancel_at_period_end) when is_atom(status) do
    normalize(Atom.to_string(status), cancel_at_period_end)
  end

  def normalize("active", true), do: :canceling
  def normalize("active", false), do: :active
  def normalize("trialing", _cancel_at_period_end), do: :trialing
  def normalize("canceling", _cancel_at_period_end), do: :canceling
  def normalize("past_due", _cancel_at_period_end), do: :past_due
  def normalize("incomplete", _cancel_at_period_end), do: :incomplete
  def normalize("unpaid", _cancel_at_period_end), do: :unpaid
  def normalize("paused", _cancel_at_period_end), do: :paused
  def normalize("canceled", _cancel_at_period_end), do: :ended
  def normalize("incomplete_expired", _cancel_at_period_end), do: :ended
  def normalize("ended", _cancel_at_period_end), do: :ended

  def normalize(unknown, _cancel_at_period_end) do
    raise ArgumentError, "unknown subscription status: #{inspect(unknown)}"
  end

  @doc """
  Returns `true` when `status` represents a live subscription that blocks
  starting a second recurring checkout or deleting the account.
  """
  @spec live?(t()) :: boolean()
  def live?(status) when status in @statuses, do: status not in [:ended, :incomplete]

  @doc """
  Decides whether a mirrored subscription currently grants its paid plan at `now`.

  `trialing`, `active`, and `canceling` always grant access. `past_due` grants
  access during the configured `past_due_grace_days` window (default 7 days from
  `past_due_since`, falling back to `updated_at`), then returns `false`.
  `incomplete`, `unpaid`, `paused`, `ended`, and `nil` never grant access.
  """
  @spec access?(map() | nil, DateTime.t(), keyword()) :: boolean()
  def access?(subscription, now \\ DateTime.utc_now(), opts \\ [])

  def access?(nil, _now, _opts), do: false

  def access?(%{status: status}, _now, _opts) when status in [:trialing, :active, :canceling],
    do: true

  def access?(%{status: :past_due} = subscription, %DateTime{} = now, opts) do
    grace_days =
      Keyword.get_lazy(opts, :past_due_grace_days, fn ->
        GoodBase.Payments.past_due_grace_days()
      end)

    since = Map.get(subscription, :past_due_since) || Map.get(subscription, :updated_at)

    cond do
      grace_days <= 0 -> false
      is_nil(since) -> false
      true -> DateTime.diff(now, since, :second) < grace_days * 86_400
    end
  end

  def access?(%{status: status}, _now, _opts)
      when status in [:incomplete, :unpaid, :paused, :ended],
      do: false
end
