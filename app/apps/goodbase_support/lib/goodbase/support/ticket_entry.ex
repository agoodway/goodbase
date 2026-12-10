defmodule GoodBase.Support.TicketEntry do
  @moduledoc """
  An append-only comment, internal note, or state-change timeline entry on a
  `GoodBase.Support.Ticket`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.User
  alias GoodBase.Support.{Message, Ticket}

  @kinds [:comment, :status_change, :assignment_change, :priority_change]

  @type kind :: :comment | :status_change | :assignment_change | :priority_change
  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "support_ticket_entries" do
    field :kind, Ecto.Enum, values: @kinds
    field :visibility, Ecto.Enum, values: Message.visibilities(), default: :public
    field :author_type, Ecto.Enum, values: Message.sender_types()
    field :body, :string
    field :metadata, :map, default: %{}

    belongs_to :ticket, Ticket
    belongs_to :author_user, User

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Valid entry kinds."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "Insert-only changeset for appending a ticket entry."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(entry \\ %__MODULE__{}, attrs) do
    entry
    |> cast(attrs, [
      :ticket_id,
      :kind,
      :visibility,
      :author_type,
      :author_user_id,
      :body,
      :metadata
    ])
    |> validate_required([:ticket_id, :kind, :visibility, :author_type])
    |> validate_comment_body()
    |> foreign_key_constraint(:ticket_id)
    |> check_constraint(:body,
      name: :support_ticket_entries_comment_body_check,
      message: "comment entries require a non-blank body"
    )
    |> check_constraint(:visibility,
      name: :support_ticket_entries_customer_visibility_check,
      message: "customer entries must be public"
    )
  end

  defp validate_comment_body(changeset) do
    if get_field(changeset, :kind) == :comment do
      changeset
      |> validate_required([:body])
      |> validate_length(:body, min: 1, max: 20_000)
      |> validate_change(:body, &validate_non_blank_body/2)
    else
      changeset
    end
  end

  defp validate_non_blank_body(:body, value) do
    if String.trim(value) == "", do: [body: "can't be blank"], else: []
  end
end
