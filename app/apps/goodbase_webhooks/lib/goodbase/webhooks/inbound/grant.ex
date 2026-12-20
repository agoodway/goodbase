defmodule GoodBase.Webhooks.Inbound.Grant do
  @moduledoc """
  One binding of an account inbound action endpoint to a service account.

  A grant records whose authority an event's action runs with: the account,
  endpoint, handler key, service account and its generation, and the exact
  permission ceiling. Identity and authority never change after insert. Each
  binding gets a fresh grant, even for the same service account, so revoking
  one never affects another. Revocation sets `revoked_at`, `revoked_by_id` and
  `revoke_reason` together and is permanent.

  Endpoints point at their `current_grant_id`; events keep the `grant_id`
  captured when they were accepted. The database constrains all three to the
  same account and endpoint.
  """
  use Ecto.Schema

  alias GoodBase.Accounts.{Account, ServiceAccount, User}
  alias GoodBase.Webhooks.Inbound.Endpoint

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "inbound_webhook_grants" do
    field :service_account_generation, :integer
    field :handler, :string
    field :permissions, {:array, :string}
    field :revoked_at, :utc_datetime_usec
    field :revoke_reason, :string

    belongs_to :account, Account
    belongs_to :endpoint, Endpoint
    belongs_to :service_account, ServiceAccount
    belongs_to :created_by, User
    belongs_to :revoked_by, User

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "True when the grant has not been revoked."
  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{revoked_at: nil}), do: true
  def active?(%__MODULE__{}), do: false
end
