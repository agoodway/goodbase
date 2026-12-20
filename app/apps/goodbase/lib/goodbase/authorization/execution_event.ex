defmodule GoodBase.Authorization.ExecutionEvent do
  @moduledoc false
  use Ecto.Schema
  alias GoodBase.{Audit, Repo}
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "execution_events" do
    field :account_id, :binary_id
    field :service_account_id, :binary_id
    field :membership_id, :binary_id
    field :user_id, :binary_id
    field :details, :map
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Records a successful protected execution in the same transaction as its effect."
  def record(%{execution: %{grant: grant, ref: ref, key: key}} = scope, permission) do
    details = %{
      permission: permission,
      resolver: key,
      execution_id: ref,
      grant_id: grant.grant_id,
      grant_generation: grant.generation,
      service_generation: scope.service_account && scope.service_account.generation
    }

    event =
      Repo.insert!(%__MODULE__{
        account_id: scope.account.id,
        service_account_id: scope.service_account && scope.service_account.id,
        membership_id: scope.account_user && scope.account_user.id,
        user_id: scope.user && scope.user.id,
        details: details
      })

    Audit.log(scope, "execution.committed", {"execution", ref},
      metadata: Map.put(details, :event_id, event.id)
    )
  end

  def record(_, _), do: :ok
end
