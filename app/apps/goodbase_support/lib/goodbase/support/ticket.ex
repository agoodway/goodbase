defmodule GoodBase.Support.Ticket do
  @moduledoc """
  A support ticket managed in `/admin/support`, created either directly in admin
  (`session_id: nil`) or from a live chat session (`session_id` set).
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.Support.{Session, TicketEntry}

  @statuses [:open, :in_progress, :waiting_on_customer, :resolved, :closed]
  @priorities [:low, :normal, :high, :urgent]
  @sources [:admin, :dashboard, :chat_customer, :chat_admin, :chat_bot]

  @type status :: :open | :in_progress | :waiting_on_customer | :resolved | :closed
  @type priority :: :low | :normal | :high | :urgent
  @type source :: :admin | :dashboard | :chat_customer | :chat_admin | :chat_bot
  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "support_tickets" do
    field :number, :integer, read_after_writes: true
    field :subject, :string
    field :description, :string
    field :status, Ecto.Enum, values: @statuses, default: :open
    field :priority, Ecto.Enum, values: @priorities, default: :normal
    field :source, Ecto.Enum, values: @sources
    field :requester_email, :string
    field :requester_name, :string
    field :reported_context, :map, default: %{}
    field :status_version, :integer, default: 1
    field :resolved_at, :utc_datetime_usec
    field :closed_at, :utc_datetime_usec

    belongs_to :account, Account
    belongs_to :requester_user, User
    belongs_to :assigned_admin, User
    belongs_to :created_by_user, User
    belongs_to :session, Session

    has_many :entries, TicketEntry, foreign_key: :ticket_id

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Valid ticket statuses."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc "Valid ticket priorities."
  @spec priorities() :: [priority()]
  def priorities, do: @priorities

  @doc "Valid ticket sources."
  @spec sources() :: [source()]
  def sources, do: @sources

  @doc "Formats a ticket's numeric identifier for display, such as `\"SUP-1001\"`."
  @spec formatted_number(t() | integer()) :: String.t()
  def formatted_number(%__MODULE__{number: number}), do: formatted_number(number)
  def formatted_number(number) when is_integer(number), do: "SUP-#{number}"

  @doc "Changeset for creating a new support ticket."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(ticket \\ %__MODULE__{}, attrs) do
    ticket
    |> cast(attrs, [
      :subject,
      :description,
      :status,
      :priority,
      :source,
      :account_id,
      :requester_user_id,
      :requester_email,
      :requester_name,
      :reported_context,
      :assigned_admin_id,
      :created_by_user_id,
      :session_id,
      :resolved_at,
      :closed_at
    ])
    |> validate_required([:subject, :description, :status, :priority, :source])
    |> validate_length(:subject, min: 1, max: 200)
    |> validate_length(:description, min: 1, max: 20_000)
    |> validate_length(:requester_name, max: 160)
    |> validate_format(:requester_email, ~r/^[^@,;\s]+@[^@,;\s]+$/,
      message: "must have the @ sign and no spaces"
    )
    |> validate_length(:requester_email, max: 160)
    |> foreign_key_constraint(:account_id)
    |> foreign_key_constraint(:requester_user_id)
    |> foreign_key_constraint(:assigned_admin_id)
    |> sync_status_timestamps()
    |> check_constraint(:requester_email,
      name: :support_tickets_requester_check,
      message: "ticket must have a requester user or email"
    )
    |> check_constraint(:status,
      name: :support_tickets_closed_at_check,
      message: "closed_at must be set if and only if status is closed"
    )
  end

  @doc """
  Changeset for updating a ticket's state (`status`, `priority`,
  `assigned_admin_id`, or requester link) guarded by
  `optimistic_lock(:status_version)`.
  """
  @spec transition_changeset(t(), map()) :: Ecto.Changeset.t()
  def transition_changeset(%__MODULE__{} = ticket, attrs) do
    ticket
    |> cast(attrs, [
      :subject,
      :status,
      :priority,
      :assigned_admin_id,
      :requester_user_id,
      :account_id,
      :resolved_at,
      :closed_at
    ])
    |> validate_length(:subject, min: 1, max: 200)
    |> foreign_key_constraint(:account_id)
    |> foreign_key_constraint(:requester_user_id)
    |> foreign_key_constraint(:assigned_admin_id)
    |> sync_status_timestamps()
    |> optimistic_lock(:status_version)
    |> check_constraint(:status,
      name: :support_tickets_closed_at_check,
      message: "closed_at must be set if and only if status is closed"
    )
  end

  defp sync_status_timestamps(changeset) do
    now = DateTime.utc_now()

    case get_change(changeset, :status) do
      :resolved ->
        changeset
        |> put_change(:resolved_at, get_field(changeset, :resolved_at) || now)
        |> put_change(:closed_at, nil)

      :closed ->
        changeset
        |> put_change(:closed_at, get_field(changeset, :closed_at) || now)

      status when status in [:open, :in_progress, :waiting_on_customer] ->
        changeset
        |> put_change(:resolved_at, nil)
        |> put_change(:closed_at, nil)

      nil ->
        changeset
    end
  end
end
