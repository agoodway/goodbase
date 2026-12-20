defmodule GoodBase.Notifications.Notification do
  @moduledoc """
  One notification: a recipient (a user in an account), its kind
  (`GoodBase.Notifications.Catalog`), an optional subject (`subject_type`
  and `subject_id`), `params` for its source's `render/2`, the acting user,
  and an optional `dedupe_key`.

  `in_app` and `email` are the deliveries resolved from the recipient's
  preferences when the row was created, and never change. Immediate email
  state is durable here: `email_attempts` (provider calls made, at most 5),
  the send lease (`email_lease_until`) and at most one terminal marker
  (`email_sent_at`, `email_failed_at`, or `email_skipped_at` with
  `email_skip_reason`). `digest_sent_at` marks a digest-routed row a sent
  digest replayed.

  Rows are written by `GoodBase.Notifications` only; nothing is cast.
  """
  use Ecto.Schema

  alias GoodBase.Accounts.{Account, User}

  @type t :: %__MODULE__{}

  @skip_reasons [:unconfirmed_email, :ineligible, :expired, :email_disabled]

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "notifications" do
    field :kind, :string
    field :subject_type, :string
    field :subject_id, :string
    field :channels, :map, default: %{}
    field :params, :map, default: %{}
    field :dedupe_key, :string
    field :in_app, Ecto.Enum, values: [:immediate, :off]
    field :email, Ecto.Enum, values: [:immediate, :digest, :off]
    field :read_at, :utc_datetime_usec
    field :email_attempts, :integer, default: 0
    field :email_lease_until, :utc_datetime_usec
    field :email_sent_at, :utc_datetime_usec
    field :email_failed_at, :utc_datetime_usec
    field :email_skipped_at, :utc_datetime_usec
    field :email_skip_reason, Ecto.Enum, values: @skip_reasons
    field :digest_sent_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec, read_after_writes: true

    belongs_to :account, Account
    belongs_to :user, User
    belongs_to :actor_user, User
  end

  @doc "The reasons an immediate email is skipped for."
  @spec skip_reasons() :: [atom()]
  def skip_reasons, do: @skip_reasons
end
