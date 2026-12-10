defmodule GoodBase.Webhooks.Delivery do
  @moduledoc """
  One event's delivery to one endpoint (unique per pair), with its own retry
  schedule: endpoints never wait on each other.

  `status` is `:pending` until an attempt succeeds or the attempts run out.
  `attempt_count` counts scheduled attempts (manual redeliveries are not
  counted). `lease_until` marks a run working on it.
  """
  use Ecto.Schema

  alias GoodBase.Accounts.Account
  alias GoodBase.Webhooks.{Attempt, Endpoint, Event}

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "webhook_deliveries" do
    field :status, Ecto.Enum, values: [:pending, :succeeded, :failed], default: :pending
    field :attempt_count, :integer, default: 0
    field :next_attempt_at, :utc_datetime_usec
    field :lease_until, :utc_datetime_usec
    field :delivered_at, :utc_datetime_usec
    field :last_status_code, :integer

    belongs_to :event, Event
    belongs_to :endpoint, Endpoint
    belongs_to :account, Account
    has_many :attempts, Attempt, preload_order: [asc: :attempted_at]

    timestamps(type: :utc_datetime_usec)
  end
end
