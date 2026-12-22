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

  `auth_header` and `auth_value` add one header to every delivery, such as
  `Authorization: Bearer <token>`, for a receiver that checks a fixed
  credential instead of the signature. The value is encrypted at rest,
  redacted from `inspect` and never returned: it is write-only.

  Only `url`, `description`, `event_types`, `auth_header` and `auth_value`
  are cast. Everything else is set by `GoodBase.Webhooks`.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.Vault.Encrypted
  alias GoodBase.Webhooks.{Catalog, UrlGuard}

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "webhook_endpoints" do
    field :url, :string
    field :description, :string
    field :event_types, {:array, :string}, default: []
    field :secret, Encrypted.Binary, namespace: "webhooks.signing_secrets", redact: true

    field :previous_secret, Encrypted.Binary,
      namespace: "webhooks.signing_secrets",
      redact: true

    field :previous_secret_expires_at, :utc_datetime_usec
    field :enabled, :boolean, default: true
    field :disabled_reason, Ecto.Enum, values: [:gone, :failing, :manual]
    field :disabled_at, :utc_datetime_usec
    field :failing_since, :utc_datetime_usec
    field :auth_header, :string
    field :auth_value, Encrypted.Binary, namespace: "webhooks.signing_secrets", redact: true

    belongs_to :account, Account

    timestamps(type: :utc_datetime_usec)
  end

  @doc "A new signing secret: `\"whsec_\"` and 32 random bytes in base64."
  @spec new_secret() :: String.t()
  def new_secret, do: "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

  # Headers the sender sets itself or that change how the request is sent.
  @reserved_headers ~w(content-type content-length host user-agent transfer-encoding
                       connection keep-alive te trailer upgrade expect proxy-authorization)
  @header_name ~r/\A[A-Za-z0-9!#$%&'*+.^_`|~-]+\z/
  @header_value ~r/\A[\x20-\x7E]+\z/

  @doc """
  Casts `url`, `description`, `event_types`, `auth_header` and `auth_value`.
  The URL must pass `GoodBase.Webhooks.UrlGuard`; each event type must be in
  the catalog or name a source with `"<key>:*"`.

  `auth_header` is a header name that the sender does not set itself (not
  `webhook-*`, `content-type`, `host` and the like). `auth_value` is
  printable ASCII without line breaks. A blank `auth_value` keeps the stored
  one, so a form never has to show it; a blank `auth_header` removes both.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(endpoint, attrs) do
    endpoint
    |> cast(drop_blank_auth_value(attrs), [
      :url,
      :description,
      :event_types,
      :auth_header,
      :auth_value
    ])
    |> update_change(:url, &String.trim/1)
    |> update_change(:event_types, &Enum.uniq/1)
    |> validate_required([:url])
    |> validate_length(:description, max: 500)
    |> validate_some_event_types()
    |> validate_change(:url, &validate_url/2)
    |> validate_change(:event_types, &validate_event_types/2)
    |> check_constraint(:event_types, name: :webhook_endpoints_event_types_not_empty)
    |> validate_auth()
  end

  @doc "True when deliveries carry an auth header."
  @spec auth?(t()) :: boolean()
  def auth?(%__MODULE__{auth_header: header, auth_value: value}),
    do: is_binary(header) and is_binary(value)

  defp drop_blank_auth_value(attrs) when is_map(attrs) do
    Map.reject(attrs, fn {key, value} ->
      key in [:auth_value, "auth_value"] and
        (is_nil(value) or (is_binary(value) and String.trim(value) == ""))
    end)
  end

  defp validate_auth(changeset) do
    changeset = update_change(changeset, :auth_header, &(&1 && blank_to_nil(String.trim(&1))))

    case get_field(changeset, :auth_header) do
      nil ->
        changeset
        |> put_change(:auth_value, nil)
        |> validate_no_auth_value()

      _header ->
        changeset
        |> validate_length(:auth_header, max: 64)
        |> validate_format(:auth_header, @header_name, message: "is not a valid header name")
        |> validate_change(:auth_header, &validate_not_reserved/2)
        |> validate_required([:auth_value], message: "enter the header's value")
        |> validate_length(:auth_value, max: 2_048)
        |> validate_format(:auth_value, @header_value,
          message: "must be printable ASCII on one line"
        )
    end
  end

  # put_change(:auth_value, nil) above clears it; only a value typed with no
  # header name is an error.
  defp validate_no_auth_value(%{params: params} = changeset) do
    if is_binary(params["auth_value"]),
      do: add_error(changeset, :auth_header, "enter the header name for this value"),
      else: changeset
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp validate_not_reserved(:auth_header, header) do
    name = String.downcase(header)

    if name in @reserved_headers or String.starts_with?(name, "webhook-"),
      do: [auth_header: "is set by the sender; choose another header"],
      else: []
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
