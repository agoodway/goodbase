defmodule GoodBase.Runtime.Production.Storage.PolicyPin do
  @moduledoc "Operator-provisioned deployment generation."
  use Ecto.Schema
  import Ecto.Query

  @primary_key {:deployment, :string, autogenerate: false}
  schema "runtime_policy_pins" do
    field(:generation, :integer)
    field(:digest, :string)
    field(:enabled, :boolean, default: false)
    field(:retention_seconds, :integer)
    field(:retention_uncertain_before, :utc_datetime_usec)
  end

  @doc "Selects the exact map compared by Policy.account/3, including the kill switch."
  @spec binding_for(binary()) :: Ecto.Query.t()
  def binding_for(deployment) do
    from(p in __MODULE__,
      where: p.deployment == ^deployment,
      select: map(p, [:deployment, :generation, :digest, :enabled])
    )
  end
end
