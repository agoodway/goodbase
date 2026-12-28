defmodule GoodBase.Runtime.Production.Storage.Approval do
  @moduledoc """
  One superadmin login that may read one account until `expires_at`. Revoking
  deletes the row. The ledger keeps who approved and revoked it.
  """
  use Ecto.Schema
  import Ecto.Query

  @primary_key false
  schema "runtime_approvals" do
    field(:grant_id, Ecto.UUID, primary_key: true)
    field(:account_id, Ecto.UUID, primary_key: true)
    field(:approved_by, Ecto.UUID)
    field(:approved_at, :utc_datetime)
    field(:expires_at, :utc_datetime)
  end

  @doc "When a login may read an account. The caller compares it with its own clock."
  @spec window(binary(), binary()) :: Ecto.Query.t()
  def window(grant_id, account_id) do
    from(a in __MODULE__,
      where: a.grant_id == ^grant_id and a.account_id == ^account_id,
      select: %{issued_at: a.approved_at, until: a.expires_at}
    )
  end
end
