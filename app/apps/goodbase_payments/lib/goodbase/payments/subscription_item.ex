defmodule GoodBase.Payments.SubscriptionItem do
  @moduledoc """
  Mirrors an individual line item on a subscription.

  On Stripe API `2026-12-16.endive`, billing period bounds live on each
  subscription item rather than the subscription root. The `role` column
  (`:base`, `:seat`, `:metered`, `:addon`) lets seat sync and metered reporting
  locate their item without inspecting Stripe price metadata.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Payments.Subscription

  @type role :: :base | :seat | :metered | :addon
  @type t :: %__MODULE__{}

  @roles [:base, :seat, :metered, :addon]

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @fields [
    :subscription_id,
    :provider_item_id,
    :provider_price_id,
    :role,
    :quantity,
    :current_period_start,
    :current_period_end
  ]

  schema "payments_subscription_items" do
    field :provider_item_id, :string
    field :provider_price_id, :string
    field :role, Ecto.Enum, values: @roles
    field :quantity, :integer, default: 1
    field :current_period_start, :utc_datetime_usec
    field :current_period_end, :utc_datetime_usec

    belongs_to :subscription, Subscription

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Returns the supported item roles."
  @spec roles() :: [role()]
  def roles, do: @roles

  @doc "Builds a changeset for inserting or updating a mirrored subscription item."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(item, attrs) do
    item
    |> cast(attrs, @fields)
    |> validate_required([:subscription_id, :provider_item_id, :provider_price_id, :role])
    |> validate_number(:quantity, greater_than_or_equal_to: 0)
    |> unique_constraint(:provider_item_id)
    |> check_constraint(:role, name: :payments_subscription_items_role_check)
    |> check_constraint(:quantity, name: :payments_subscription_items_quantity_check)
  end
end
