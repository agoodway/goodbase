defmodule GoodBase.Notifications.Preference do
  @moduledoc """
  A user's override of one kind's delivery on one channel in one account.
  A missing row means the kind's built-in default.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.Notifications.Catalog

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "notification_preferences" do
    field :kind, :string
    field :channel, Ecto.Enum, values: [:in_app, :email, :custom]
    field :channels, :map, default: %{}
    field :delivery, Ecto.Enum, values: [:immediate, :digest, :off]

    belongs_to :account, Account
    belongs_to :user, User

    timestamps()
  end

  @doc """
  Validates `channel` and `delivery`. The kind is validated by the context;
  `account_id` and `user_id` are set by it.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(preference, attrs) do
    preference
    |> cast(attrs, [:kind, :channel, :delivery])
    |> validate_required([:kind, :channel, :delivery])
    |> validate_delivery()
  end

  defp validate_delivery(changeset) do
    channel = get_field(changeset, :channel)
    delivery = get_field(changeset, :delivery)

    if channel && delivery && delivery not in Catalog.deliveries(channel),
      do: add_error(changeset, :delivery, "is not allowed on this channel"),
      else: changeset
  end
end
