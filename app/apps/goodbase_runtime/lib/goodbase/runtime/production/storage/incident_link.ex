defmodule GoodBase.Runtime.Production.Storage.IncidentLink do
  @moduledoc "Mutable delivery state for one sealed incident. External IDs require live sink verification."
  use Ecto.Schema
  import Ecto.Query
  alias GoodBase.Runtime.Production.Storage.Incident

  @primary_key {:incident_id, :string, autogenerate: false}
  schema "runtime_incident_links" do
    field(:deployment, :string)
    field(:account_id, Ecto.UUID)
    field(:sink, :string)

    field(:state, Ecto.Enum,
      values: [:off, :unavailable, :pending, :linked, :unmatched, :failed, :removed]
    )

    field(:external_id, Ecto.UUID)
    field(:attempts, :integer, default: 0)
    field(:due_at, :utc_datetime_usec)
  end

  @doc "Restricts reverse lookup to a verified occurrence and a still-visible parent."
  @spec reverse(map(), binary(), binary()) :: Ecto.Query.t()
  def reverse(%{deployment: deployment, account_id: account_id} = tenant, sink, occurrence_id) do
    from(l in __MODULE__,
      join: i in ^Incident.visible(tenant),
      on: i.id == l.incident_id,
      where: l.deployment == ^deployment and l.account_id == ^account_id,
      where: l.sink == ^sink and l.external_id == ^occurrence_id and l.state == :linked,
      select: i
    )
  end
end
