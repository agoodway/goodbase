defmodule GoodBase.Webhooks.Event do
  @moduledoc """
  One emitted event. `body` is the JSON envelope (`id`, `type`,
  `occurred_at`, `account`, `data`) encoded once at emit time: every attempt
  to every endpoint signs and sends these exact bytes. `test` marks an event
  from a test send.
  """
  use Ecto.Schema

  alias GoodBase.Accounts.Account

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  schema "webhook_events" do
    field :type, :string
    field :body, :string
    field :test, :boolean, default: false
    field :occurred_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec, read_after_writes: true

    belongs_to :account, Account
  end
end
