defmodule GoodBase.Accounts.ServiceAccount do
  @moduledoc """
  A workload identity of one account. Its ID is never a credential: it acts
  through an internal execution or a `GoodBase.ServiceAccounts.Credential`.
  `effective_permissions` is what the first may use, and
  `external_effective_permissions` what the second may use.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.StorableText

  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "service_accounts" do
    field :account_id, :binary_id
    field :creator_id, :binary_id
    field :name, :string
    field :purpose, :string
    field :reason, :string
    field :generation, :integer, default: 1
    field :lock_version, :integer, default: 1
    field :status, Ecto.Enum, values: [:active, :suspended, :revoked], default: :active
    field :daily_usd_cents, :integer
    field :assigned_permissions, {:array, :string}, virtual: true, default: []
    field :effective_permissions, {:array, :string}, virtual: true, default: []
    field :external_effective_permissions, {:array, :string}, virtual: true, default: []
    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(service, attrs) do
    service
    |> cast(attrs, [:name, :purpose, :daily_usd_cents], empty_values: [])
    |> update_change(:name, &(present(&1) && String.trim(&1)))
    |> update_change(:purpose, &present/1)
    |> validate_required([:name, :purpose])
    |> StorableText.validate(:name, 100)
    |> StorableText.validate(:purpose, 500)
    |> validate_number(:daily_usd_cents,
      greater_than_or_equal_to: 0,
      less_than: 9_223_372_036_854_775_808
    )
    |> unique_constraint(:name, name: :live_service_name)
  end

  # The cast keeps empty strings so that a blank daily cap is an error, not "no
  # cap". `validate_required/2` then takes a blank name for a value.
  defp present(nil), do: nil
  defp present(value), do: if(String.trim(value) != "", do: value)
end

defmodule GoodBase.Accounts.ServiceAccount.Permission do
  @moduledoc false
  use Ecto.Schema
  @primary_key false
  schema "service_account_permissions" do
    field :account_id, :binary_id
    field :service_account_id, :binary_id
    field :name, :string
  end
end

defmodule GoodBase.Accounts.ServiceAccount.Event do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "service_account_events" do
    field :account_id, :binary_id
    field :service_account_id, :binary_id
    field :actor_id, :binary_id
    field :action, :string
    field :details, :map
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
