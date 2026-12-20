defmodule GoodBase.Runtime.Production.Storage.Quota do
  @moduledoc """
  One lockable counter per budget. Reset fixed windows in place under lock.
  Deployment totals have no account. Storage totals include pending reservations.
  """
  use Ecto.Schema
  import Ecto.Query

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  schema "runtime_quotas" do
    field(:deployment, :string)
    field(:account_id, Ecto.UUID)
    field(:grant_id, Ecto.UUID)

    field(:metric, Ecto.Enum,
      values: [:reads, :captures, :storage, :concurrent_reads, :cooldown, :drops]
    )

    field(:rule_id, :string)
    field(:action, :string)
    field(:reason, :string)
    field(:window_start, :utc_datetime_usec)
    field(:expires_at, :utc_datetime_usec)
    field(:count, :integer, default: 0)
    field(:bytes, :integer, default: 0)
  end

  @doc "Only shared totals, for locking before tenant counters."
  @spec deployment(binary()) :: Ecto.Query.t()
  def deployment(name) do
    from(q in __MODULE__, where: q.deployment == ^name and is_nil(q.account_id))
  end

  @doc "Account counters including grant, cooldown and suppression buckets."
  @spec scoped(map()) :: Ecto.Query.t()
  def scoped(%{deployment: deployment, account_id: account_id}) do
    from(q in __MODULE__, where: q.deployment == ^deployment and q.account_id == ^account_id)
  end
end
