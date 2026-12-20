defmodule GoodBase.Webhooks.Attempt do
  @moduledoc """
  One HTTP attempt of a delivery: the status code (nil when no response
  arrived), how long it took, the error, and the first 4 KB of the response
  body. The body is text from the receiver, not to be trusted.
  """
  use Ecto.Schema

  alias GoodBase.Webhooks.Delivery

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "webhook_attempts" do
    field :attempted_at, :utc_datetime_usec
    field :manual, :boolean, default: false
    field :status_code, :integer
    field :duration_ms, :integer
    field :error, :string
    field :response_body, :string

    belongs_to :delivery, Delivery
  end
end
