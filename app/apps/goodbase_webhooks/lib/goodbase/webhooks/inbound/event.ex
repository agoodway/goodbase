defmodule GoodBase.Webhooks.Inbound.Event do
  @moduledoc """
  One accepted inbound webhook event stored in the durable inbox.

  `raw_body` holds the exact bytes received on the wire; `headers` holds a
  sanitized map with secret headers removed. `payload` is a virtual field
  populated with the decoded JSON map (when valid JSON) before calling
  `handler.handle_event/1`.
  """
  use Ecto.Schema

  alias GoodBase.Accounts.Account
  alias GoodBase.Webhooks.Inbound.{Attempt, Endpoint, Grant}

  @type status :: :pending | :processed | :ignored | :failed
  @type t :: %__MODULE__{}

  @statuses [:pending, :processed, :ignored, :failed]

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "inbound_webhook_events" do
    field :handler, :string
    field :plugin_id, :string
    field :plugin_activation, :string
    field :plugin_capability, :string
    field :plugin_contract_id, :string
    field :plugin_generation, Ecto.UUID
    field :external_id, :string
    field :event_type, :string
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :raw_body, :string
    field :headers, :map, default: %{}
    field :attempt_count, :integer, default: 0
    field :next_attempt_at, :utc_datetime_usec
    field :lease_until, :utc_datetime_usec
    field :processed_at, :utc_datetime_usec
    field :last_error, :string
    field :received_at, :utc_datetime_usec

    field :payload, :any, virtual: true

    belongs_to :endpoint, Endpoint
    belongs_to :account, Account
    belongs_to :grant, Grant
    has_many :attempts, Attempt

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Every valid event status."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc "Populates the virtual `:payload` field by decoding `raw_body` as JSON when possible."
  @spec with_decoded_payload(t()) :: t()
  def with_decoded_payload(%__MODULE__{raw_body: raw_body} = event) do
    payload =
      case Jason.decode(raw_body) do
        {:ok, decoded} when is_map(decoded) or is_list(decoded) -> decoded
        _other -> nil
      end

    %{event | payload: payload}
  end
end
