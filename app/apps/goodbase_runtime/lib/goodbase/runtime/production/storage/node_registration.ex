defmodule GoodBase.Runtime.Production.Storage.NodeRegistration do
  @moduledoc "One short-lived registration per tenant and boot. Routing stays outside storage."
  use Ecto.Schema
  import Ecto.Query

  @primary_key false
  schema "runtime_nodes" do
    field(:deployment, :string, primary_key: true)
    field(:account_id, Ecto.UUID, primary_key: true)
    field(:runtime_id, :string, primary_key: true)
    field(:generation, :integer)
    field(:digest, :string)
    field(:release_id, :string)
    field(:schema_version, :string, default: "runtime.production.v1")
    field(:projection, :string, default: "prod-v1")
    field(:last_seen_at, :utc_datetime_usec)
    field(:expires_at, :utc_datetime_usec)
  end

  @doc "Restricts discovery to fresh registrations compatible with the verified pin."
  @spec live(GoodBase.Runtime.Production.Policy.pin(), binary()) :: Ecto.Query.t()
  def live(
        %{deployment: deployment, enabled: true, generation: generation, digest: digest},
        account_id
      ) do
    from(n in __MODULE__,
      where: n.deployment == ^deployment and n.account_id == ^account_id,
      where: n.generation == ^generation and n.digest == ^digest,
      where: n.schema_version == "runtime.production.v1" and n.projection == "prod-v1",
      where: n.last_seen_at <= fragment("statement_timestamp() AT TIME ZONE 'UTC'"),
      where: n.expires_at > fragment("statement_timestamp() AT TIME ZONE 'UTC'")
    )
  end
end
