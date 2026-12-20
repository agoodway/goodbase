defmodule GoodBase.Webhooks.Endpoint do
  @moduledoc """
  An account's webhook endpoint: where to send, which event types, and the
  signing secrets.

  `event_types` holds type names or `"<source key>:*"` for every type of a
  source (`GoodBase.Webhooks.Catalog.matches?/2`). `secret` and
  `previous_secret` are encrypted at rest and redacted from `inspect`; the
  previous secret also signs until `previous_secret_expires_at`, after a
  rotation. A disabled endpoint has a `disabled_reason`: `:gone` (it answered
  410), `:failing` (every delivery failed for 5 days) or `:manual`.

  Only `url`, `description` and `event_types` are cast. Everything else is
  set by `GoodBase.Webhooks`.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.Webhooks.{Catalog, Encrypted, UrlGuard}

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "webhook_endpoints" do
    field :url, :string
    field :description, :string
    field :event_types, {:array, :string}, default: []
    field :secret, Encrypted.Binary, redact: true
    field :previous_secret, Encrypted.Binary, redact: true
    field :previous_secret_expires_at, :utc_datetime_usec
    field :enabled, :boolean, default: true
    field :disabled_reason, Ecto.Enum, values: [:gone, :failing, :manual]
    field :disabled_at, :utc_datetime_usec
    field :failing_since, :utc_datetime_usec

    belongs_to :account, Account

    timestamps(type: :utc_datetime_usec)
  end

  @doc "A new signing secret: `\"whsec_\"` and 32 random bytes in base64."
  @spec new_secret() :: String.t()
  def new_secret, do: "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

  @doc """
  Casts `url`, `description` and `event_types`. The URL must pass
  `GoodBase.Webhooks.UrlGuard`; each event type must be in the catalog or name
  a source with `"<key>:*"`.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(endpoint, attrs) do
    endpoint
    |> cast(attrs, [:url, :description, :event_types])
    |> update_change(:url, &String.trim/1)
    |> update_change(:event_types, &Enum.uniq/1)
    |> validate_required([:url])
    |> validate_length(:description, max: 500)
    |> validate_some_event_types()
    |> validate_change(:url, &validate_url/2)
    |> validate_change(:event_types, &validate_event_types/2)
    |> check_constraint(:event_types, name: :webhook_endpoints_event_types_not_empty)
  end

  # The default is [], so an empty list is often no change at all.
  defp validate_some_event_types(changeset) do
    case get_field(changeset, :event_types) do
      [_ | _] -> changeset
      _empty -> add_error(changeset, :event_types, "pick at least one event type")
    end
  end

  defp validate_url(:url, url) do
    case UrlGuard.check(url) do
      {:ok, _} -> []
      {:error, reason} -> [url: UrlGuard.message(reason)]
    end
  end

  defp validate_event_types(:event_types, types) do
    source_keys = MapSet.new(Catalog.sources(), & &1.key())

    case Enum.reject(types, &known_type?(&1, source_keys)) do
      [] -> []
      unknown -> [event_types: "unknown event types: #{Enum.join(unknown, ", ")}"]
    end
  end

  defp known_type?(type, source_keys) when is_binary(type) do
    case String.split(type, ":", parts: 2) do
      [key, "*"] -> MapSet.member?(source_keys, key)
      _other -> Catalog.type?(type)
    end
  end

  defp known_type?(_type, _source_keys), do: false
end
