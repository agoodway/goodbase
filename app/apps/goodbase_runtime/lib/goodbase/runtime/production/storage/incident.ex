defmodule GoodBase.Runtime.Production.Storage.Incident do
  @moduledoc """
  A tenant-bound reservation and its one-way seal. Pending rows have a deadline
  and reserved bytes. Only sealed rows have evidence and its encoded byte count.
  """
  use Ecto.Schema
  import Ecto.Query

  @projections ~w(prod-v1 prod-operation-v1)

  @primary_key {:id, :string, autogenerate: false}
  schema "runtime_incidents" do
    field(:kind, :any, virtual: true, default: :incident)
    field(:deployment, :string)
    field(:account_id, Ecto.UUID)
    field(:generation, :integer)
    field(:runtime_id, :string)
    field(:release_id, :string)
    field(:epoch, :string)
    field(:root_id, :string)
    field(:rule_id, :string)
    field(:action, :string)
    field(:observation_id, :string)
    field(:trigger_event_id, :string)
    field(:link, Ecto.Enum, values: [:off, :existing, :local_performance], default: :off)
    field(:triggered_at, :utc_datetime_usec)
    field(:expires_at, :utc_datetime_usec)
    field(:state, Ecto.Enum, values: [:pending, :sealed, :abandoned], default: :pending)
    field(:reserved_at, :utc_datetime_usec)
    field(:pending_until, :utc_datetime_usec)
    field(:reserved_bytes, :integer)
    field(:sealed_at, :utc_datetime_usec)
    field(:schema_version, :string, default: "runtime.production.v1")
    field(:projection, :string, default: "prod-v1")
    field(:encoded_bytes, :integer)
    field(:evidence, :map, redact: true)
  end

  @doc """
  Stored projections this release can read. prod-operation-v1 is prod-v1 plus an
  internal operation entry. The entry is absent if it was invalid or did not fit.
  """
  @spec projections() :: [binary()]
  def projections, do: @projections

  @doc "Base query for claim and maintenance transactions, including pending rows."
  @spec scoped(map()) :: Ecto.Query.t()
  def scoped(%{deployment: deployment, account_id: account_id}) do
    from(i in __MODULE__, where: i.deployment == ^deployment and i.account_id == ^account_id)
  end

  @doc "Readable headers and evidence before pagination. Still requires fresh authorization."
  @spec visible(map()) :: Ecto.Query.t()
  def visible(tenant) do
    from(i in scoped(tenant),
      where:
        i.state == :sealed and i.projection in ^@projections and
          i.schema_version == "runtime.production.v1",
      where: i.expires_at > fragment("statement_timestamp() AT TIME ZONE 'UTC'")
    )
  end
end
