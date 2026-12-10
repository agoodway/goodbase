defmodule GoodBase.Support.UnansweredReminder do
  @moduledoc """
  Fenced delivery ledger entry for unanswered human-support chat reminders.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Support.{Message, Session}

  @states [:queued, :sending, :sent, :cancelled, :failed, :uncertain]

  @type state :: :queued | :sending | :sent | :cancelled | :failed | :uncertain
  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "support_unanswered_reminders" do
    field :state, Ecto.Enum, values: @states, default: :queued
    field :claim_token, :binary_id
    field :claimed_at, :utc_datetime_usec
    field :attempt_count, :integer, default: 0
    field :sent_at, :utc_datetime_usec
    field :recipient_email, :string
    field :last_error, :string

    belongs_to :session, Session
    belongs_to :anchor_message, Message

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Valid reminder states."
  @spec states() :: [state()]
  def states, do: @states

  @doc "Changeset for enqueueing a reminder."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(reminder \\ %__MODULE__{}, attrs) do
    reminder
    |> cast(attrs, [:session_id, :anchor_message_id, :recipient_email, :state])
    |> validate_required([:session_id, :anchor_message_id, :state])
    |> unique_constraint([:session_id, :anchor_message_id])
  end
end
