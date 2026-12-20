defmodule GoodBase.Support.Session do
  @moduledoc """
  A live support chat session owned by an authenticated user, an anonymous
  visitor (by hashed cookie token), or both after sign-in merge.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.Support.{Message, Ticket}

  @statuses [:open, :waiting_on_support, :waiting_on_customer, :closed]
  @responder_modes [:human, :bot]
  @short_code_alphabet ~c"23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
  @short_code_length 6

  @type status :: :open | :waiting_on_support | :waiting_on_customer | :closed
  @type responder_mode :: :human | :bot
  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "support_sessions" do
    field :short_code, :string
    field :visitor_token_hash, :binary
    field :visitor_name, :string
    field :visitor_email, :string
    field :ga_visitor_id, :binary_id
    field :visitor_context, :map, default: %{}
    field :status, Ecto.Enum, values: @statuses, default: :open
    field :responder_mode, Ecto.Enum, values: @responder_modes, default: :human
    field :bot_turn_count, :integer, default: 0
    field :status_version, :integer, default: 1
    field :last_message_at, :utc_datetime_usec
    field :last_customer_message_at, :utc_datetime_usec
    field :last_support_message_at, :utc_datetime_usec
    field :closed_at, :utc_datetime_usec

    belongs_to :account, Account
    belongs_to :user, User
    belongs_to :assigned_admin, User

    has_many :messages, Message, foreign_key: :session_id
    has_many :tickets, Ticket, foreign_key: :session_id

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Valid session status values."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc "Valid session responder mode values."
  @spec responder_modes() :: [responder_mode()]
  def responder_modes, do: @responder_modes

  @doc "Generates a 6-character unambiguous alphanumeric short code."
  @spec generate_short_code() :: String.t()
  def generate_short_code do
    for _ <- 1..@short_code_length, into: "" do
      <<Enum.random(@short_code_alphabet)>>
    end
  end

  @doc "Changeset for creating a new support session."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(session \\ %__MODULE__{}, attrs) do
    session
    |> cast(attrs, [
      :short_code,
      :account_id,
      :user_id,
      :visitor_token_hash,
      :visitor_name,
      :visitor_email,
      :ga_visitor_id,
      :visitor_context,
      :status,
      :responder_mode,
      :assigned_admin_id,
      :last_message_at,
      :last_customer_message_at,
      :last_support_message_at,
      :closed_at
    ])
    |> maybe_put_short_code()
    |> validate_required([:short_code, :status, :responder_mode])
    |> validate_email(:visitor_email)
    |> validate_length(:visitor_name, max: 120)
    |> check_constraint(:user_id,
      name: :support_sessions_owner_check,
      message: "session must have a user or visitor token"
    )
    |> check_constraint(:status,
      name: :support_sessions_closed_at_check,
      message: "closed_at must be set if and only if status is closed"
    )
    |> unique_constraint(:short_code)
  end

  @doc """
  Changeset for stateful transitions (`status`, `responder_mode`,
  `assigned_admin_id`, `bot_turn_count`, timestamps) guarded by
  `optimistic_lock(:status_version)`.
  """
  @spec transition_changeset(t(), map()) :: Ecto.Changeset.t()
  def transition_changeset(%__MODULE__{} = session, attrs) do
    session
    |> cast(attrs, [
      :status,
      :responder_mode,
      :assigned_admin_id,
      :bot_turn_count,
      :last_message_at,
      :last_customer_message_at,
      :last_support_message_at,
      :closed_at,
      :visitor_name,
      :visitor_email,
      :account_id,
      :user_id,
      :ga_visitor_id,
      :visitor_context
    ])
    |> sync_closed_at()
    |> validate_email(:visitor_email)
    |> validate_length(:visitor_name, max: 120)
    |> validate_number(:bot_turn_count, greater_than_or_equal_to: 0)
    |> optimistic_lock(:status_version)
    |> check_constraint(:status,
      name: :support_sessions_closed_at_check,
      message: "closed_at must be set if and only if status is closed"
    )
  end

  defp maybe_put_short_code(changeset) do
    case get_field(changeset, :short_code) do
      nil -> put_change(changeset, :short_code, generate_short_code())
      _ -> changeset
    end
  end

  defp sync_closed_at(changeset) do
    case get_change(changeset, :status) do
      :closed ->
        if is_nil(get_field(changeset, :closed_at)),
          do: put_change(changeset, :closed_at, DateTime.utc_now()),
          else: changeset

      status when status in [:open, :waiting_on_support, :waiting_on_customer] ->
        put_change(changeset, :closed_at, nil)

      nil ->
        changeset
    end
  end

  defp validate_email(changeset, field) do
    changeset
    |> validate_format(field, ~r/^[^@,;\s]+@[^@,;\s]+$/,
      message: "must have the @ sign and no spaces"
    )
    |> validate_length(field, max: 160)
  end
end
