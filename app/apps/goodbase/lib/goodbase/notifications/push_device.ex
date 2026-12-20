defmodule GoodBase.Notifications.PushDevice do
  @moduledoc "One user's installation, bound to the server's APNs topic and environment."
  use Ecto.Schema

  @type t :: %__MODULE__{}
  @primary_key {:installation_id, :binary_id, autogenerate: false}
  schema "push_devices" do
    belongs_to :user, GoodBase.Accounts.User, type: :binary_id
    field :topic, :string
    field :environment, Ecto.Enum, values: [:sandbox, :production]
    field :token, :string, redact: true
    field :inserted_at, :utc_datetime_usec, read_after_writes: true
    field :updated_at, :utc_datetime_usec
  end
end
