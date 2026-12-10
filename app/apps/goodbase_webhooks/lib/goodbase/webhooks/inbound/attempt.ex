defmodule GoodBase.Webhooks.Inbound.Attempt do
  @moduledoc """
  One execution attempt of an inbound webhook handler for an
  `GoodBase.Webhooks.Inbound.Event`.
  """
  use Ecto.Schema

  alias GoodBase.Webhooks.Inbound.Event

  @type outcome :: :processed | :ignored | :failed
  @type t :: %__MODULE__{}

  @outcomes [:processed, :ignored, :failed]

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "inbound_webhook_attempts" do
    field :attempted_at, :utc_datetime_usec
    field :manual, :boolean, default: false
    field :outcome, Ecto.Enum, values: @outcomes
    field :duration_ms, :integer
    field :error, :string

    belongs_to :event, Event
  end

  @doc "Every valid attempt outcome."
  @spec outcomes() :: [outcome()]
  def outcomes, do: @outcomes
end
