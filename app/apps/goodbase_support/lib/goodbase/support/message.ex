defmodule GoodBase.Support.Message do
  @moduledoc """
  An append-only message in a `GoodBase.Support.Session`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.User
  alias GoodBase.Support.Session

  @sender_types [:customer, :admin, :bot, :system]
  @visibilities [:public, :internal]

  @type sender_type :: :customer | :admin | :bot | :system
  @type visibility :: :public | :internal
  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "support_messages" do
    field :sender_type, Ecto.Enum, values: @sender_types
    field :sender_label, :string
    field :visibility, Ecto.Enum, values: @visibilities, default: :public
    field :body, :string
    field :metadata, :map, default: %{}
    field :external_id, :string

    belongs_to :session, Session
    belongs_to :sender_user, User

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Valid sender types."
  @spec sender_types() :: [sender_type()]
  def sender_types, do: @sender_types

  @doc "Valid visibility values."
  @spec visibilities() :: [visibility()]
  def visibilities, do: @visibilities

  @doc "Insert-only changeset for appending a message."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(message \\ %__MODULE__{}, attrs) do
    message
    |> cast(attrs, [
      :session_id,
      :sender_type,
      :sender_user_id,
      :sender_label,
      :visibility,
      :body,
      :metadata,
      :external_id
    ])
    |> validate_required([:session_id, :sender_type, :visibility, :body])
    |> validate_length(:body, min: 1, max: 16_000)
    |> validate_length(:sender_label, max: 160)
    |> validate_length(:external_id, max: 200)
    |> foreign_key_constraint(:session_id)
    |> unique_constraint(:external_id, name: :support_messages_session_external_id_index)
    |> check_constraint(:sender_user_id,
      name: :support_messages_bot_system_sender_check,
      message: "bot and system messages cannot reference a user"
    )
    |> check_constraint(:visibility,
      name: :support_messages_customer_visibility_check,
      message: "customer messages must be public"
    )
  end
end
