defmodule GoodBase.Runtime.Production.Storage.AccessEvent do
  @moduledoc """
  Daily UTC ledger. Pre-auth events use only Ledger.pre_auth/4 fields.
  System transitions use the transition as operation and the attachment state
  as disposition for attachment work. Partition maintenance is privileged.
  """
  use Ecto.Schema

  @primary_key false
  schema "runtime_access_events" do
    field(:at, :utc_datetime_usec, primary_key: true)
    field(:request_id, :string, primary_key: true)

    field(:operation, Ecto.Enum,
      primary_key: true,
      values: [
        :nodes,
        :observations,
        :observation,
        :incidents,
        :incident,
        :operation_examples,
        :login_approved,
        :login_revoked,
        :policy_activated,
        :policy_disabled,
        :reserved,
        :sealed,
        :abandoned,
        :purged,
        :attachment,
        :drops
      ]
    )

    field(:disposition, Ecto.Enum,
      primary_key: true,
      values: [
        :attempt,
        :interrupted,
        :denied,
        :failed,
        :complete,
        :partial,
        :off,
        :unavailable,
        :pending,
        :linked,
        :unmatched,
        :removed
      ]
    )

    field(:reason, Ecto.Enum,
      values: [
        :unauthenticated,
        :forbidden,
        :invalid_request,
        :rate_limited,
        :not_found,
        :policy_unavailable,
        :audit_unavailable,
        :store_unavailable,
        :node_unavailable,
        :deadline,
        :incompatible_version,
        :interrupted
      ]
    )

    field(:deployment, :string)
    field(:account_id, Ecto.UUID)
    field(:generation, :integer)
    field(:actor, Ecto.Enum, values: [:human, :agent, :system])
    field(:grant_id, Ecto.UUID)
    field(:user_id, Ecto.UUID)
    field(:rule_id, :string)
    field(:purpose, Ecto.Enum, values: [:incident, :investigation, :verification])
    field(:runtime_id, :string)
    field(:incident_id, :string)
    field(:observation_id, :string)
    field(:gap_codes, {:array, :string})
    field(:bytes, :integer)
    field(:elapsed_us, :integer)
    field(:count, :integer)
  end
end
