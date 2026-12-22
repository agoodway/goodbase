defmodule GoodBase.Webhooks.Inbound.Endpoint do
  @moduledoc """
  An inbound webhook receiver endpoint: its opaque public URL token
  (`whin_...`), handler module key, verification configuration, and
  vault-encrypted signing secrets.

  `account_id` is `nil` for installation-wide endpoints managed by
  superadmins, and kept nullable so account-scoped endpoints can share the
  same table and URL space later.

  `secret` and `previous_secret` are encrypted at rest in the
  `"webhooks.signing_secrets"` vault namespace and redacted from `inspect`.
  During a rotation, both secrets remain valid until
  `previous_secret_expires_at`.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.Vault.Encrypted
  alias GoodBase.Webhooks.Inbound.{Catalog, Grant}

  @type auth_type :: :standard_webhooks | :hmac_sha256 | :bearer | :header_secret | :custom
  @type t :: %__MODULE__{}

  @auth_types [:standard_webhooks, :hmac_sha256, :bearer, :header_secret, :custom]
  @configurable_auth_types [:standard_webhooks, :hmac_sha256, :bearer, :header_secret]
  @max_secret_bytes 512

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "inbound_webhook_endpoints" do
    field :name, :string
    field :description, :string
    field :token, :string
    field :handler, :string
    field :plugin_id, :string
    field :plugin_activation, :string
    field :plugin_capability, :string
    field :plugin_contract_id, :string
    field :plugin_generation, Ecto.UUID, virtual: true
    field :verification_started_at, :utc_datetime_usec, virtual: true
    field :auth_type, Ecto.Enum, values: @auth_types
    field :auth_config, :map, default: %{}
    field :secret, Encrypted.Binary, namespace: "webhooks.signing_secrets", redact: true

    field :previous_secret, Encrypted.Binary,
      namespace: "webhooks.signing_secrets",
      redact: true

    field :previous_secret_expires_at, :utc_datetime_usec
    field :enabled, :boolean, default: true
    field :last_received_at, :utc_datetime_usec

    belongs_to :account, Account
    belongs_to :current_grant, Grant

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Every supported `auth_type`."
  @spec auth_types() :: [auth_type()]
  def auth_types, do: @auth_types

  @doc "Built-in `auth_type` values selectable for `:configurable` handlers."
  @spec configurable_auth_types() :: [auth_type()]
  def configurable_auth_types, do: @configurable_auth_types

  @doc "Generates a new opaque public URL token: `whin_` plus 32 random URL-safe bytes."
  @spec new_token() :: String.t()
  def new_token do
    "whin_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end

  @doc """
  Generates a fresh secret formatted for `auth_type`: `whsec_<base64>` for
  `:standard_webhooks`, or 32 URL-safe random bytes otherwise.
  """
  @spec new_secret(auth_type()) :: String.t()
  def new_secret(:standard_webhooks) do
    "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))
  end

  def new_secret(_other) do
    Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end

  @doc """
  Active secrets for `endpoint` at `now`: `[secret]` or `[secret, previous_secret]`
  while `previous_secret_expires_at` is in the future.
  """
  @spec active_secrets(t(), DateTime.t()) :: [String.t()]
  def active_secrets(%__MODULE__{secret: secret} = endpoint, now \\ DateTime.utc_now()) do
    case previous_secret_if_active(endpoint, now) do
      nil -> [secret]
      prev -> [secret, prev]
    end
  end

  @doc "Returns `previous_secret` when unexpired at `now`, else `nil`."
  @spec previous_secret_if_active(t(), DateTime.t()) :: String.t() | nil
  def previous_secret_if_active(endpoint, now \\ DateTime.utc_now())

  def previous_secret_if_active(
        %__MODULE__{previous_secret: prev, previous_secret_expires_at: expires_at},
        now
      )
      when is_binary(prev) and not is_nil(expires_at) do
    if DateTime.compare(expires_at, now) == :gt, do: prev, else: nil
  end

  def previous_secret_if_active(_endpoint, _now), do: nil

  @doc """
  Validates a caller-provided secret for `auth_type`. Returns `:ok` or
  `{:error, message}`.
  """
  @spec validate_secret(auth_type() | nil, term()) :: :ok | {:error, String.t()}
  def validate_secret(auth_type, secret) when is_binary(secret) do
    trimmed = String.trim(secret)

    cond do
      trimmed == "" ->
        {:error, "can't be blank"}

      byte_size(trimmed) > @max_secret_bytes ->
        {:error, "must be at most #{@max_secret_bytes} bytes"}

      auth_type == :standard_webhooks ->
        validate_standard_webhooks_secret(trimmed)

      true ->
        :ok
    end
  end

  def validate_secret(_auth_type, _secret), do: {:error, "must be a string"}

  defp validate_standard_webhooks_secret("whsec_" <> encoded) when encoded != "" do
    case Base.decode64(encoded) do
      {:ok, bytes} when byte_size(bytes) > 0 -> :ok
      _other -> {:error, "must be a whsec_-prefixed base64 string"}
    end
  end

  defp validate_standard_webhooks_secret(_other) do
    {:error, "must be a whsec_-prefixed base64 string"}
  end

  @doc """
  Changeset for creating a new inbound endpoint. `token`, `account_id`, and
  generated/validated `secret` are applied explicitly rather than blindly cast.
  """
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(endpoint, attrs) do
    endpoint
    |> cast(attrs, [:name, :description, :handler, :auth_type, :auth_config, :enabled])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name, :handler])
    |> validate_length(:name, max: 120)
    |> validate_length(:description, max: 500)
    |> apply_handler_verifier()
    |> validate_auth_config()
    |> unique_constraint(:token)
  end

  @doc """
  Changeset for updating an existing inbound endpoint. `account_id`, `handler`,
  and `token` are immutable; `auth_type` and `auth_config` may change only when
  the endpoint's handler is eligible and declares `verifier: :configurable`.
  """
  @spec update_changeset(t(), map()) :: Ecto.Changeset.t()
  def update_changeset(%__MODULE__{} = endpoint, attrs) do
    target_scope = target_scope(endpoint)

    allowed =
      case handler_verifier_for_scope(endpoint.handler, target_scope) do
        {:ok, :configurable} -> [:name, :description, :enabled, :auth_type, :auth_config]
        _pinned -> [:name, :description, :enabled]
      end

    endpoint
    |> cast(attrs, allowed)
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name])
    |> validate_length(:name, max: 120)
    |> validate_length(:description, max: 500)
    |> validate_configurable_auth(endpoint.handler, target_scope)
    |> validate_auth_config()
  end

  defp apply_handler_verifier(changeset) do
    case get_field(changeset, :handler) do
      nil ->
        changeset

      handler_key ->
        target_scope = target_scope(changeset.data)

        case handler_verifier_for_scope(handler_key, target_scope) do
          {:ok, :configurable} ->
            validate_configurable_auth(changeset, handler_key, target_scope)

          {:ok, {auth_type, auth_config}} ->
            changeset
            |> put_change(:auth_type, auth_type)
            |> put_change(:auth_config, auth_config)

          {:error, :ineligible} ->
            add_error(changeset, :handler, "is not available for #{target_scope} endpoints")

          {:error, :unknown} ->
            add_error(changeset, :handler, "is not a registered inbound handler")
        end
    end
  end

  defp validate_configurable_auth(changeset, handler_key, target_scope) do
    case handler_verifier_for_scope(handler_key, target_scope) do
      {:ok, :configurable} ->
        changeset
        |> validate_required([:auth_type])
        |> validate_inclusion(:auth_type, @configurable_auth_types,
          message: "must be a built-in verifier"
        )

      _other ->
        changeset
    end
  end

  defp handler_verifier_for_scope(handler_key, target_scope) do
    with {:ok, descriptor} <- Catalog.descriptor_for_scope(handler_key, target_scope),
         {:ok, normalized} <- Catalog.verifier(descriptor) do
      {:ok, normalized}
    else
      {:error, :ineligible} -> {:error, :ineligible}
      _ -> {:error, :unknown}
    end
  end

  defp target_scope(%__MODULE__{account_id: nil}), do: :installation
  defp target_scope(%__MODULE__{}), do: :account

  defp validate_auth_config(changeset) do
    auth_type = get_field(changeset, :auth_type)
    config = normalize_config_keys(get_field(changeset, :auth_config) || %{})
    changeset = put_change(changeset, :auth_config, config)

    case check_auth_config(auth_type, config) do
      {:ok, cleaned} -> put_change(changeset, :auth_config, cleaned)
      {:error, message} -> add_error(changeset, :auth_config, message)
    end
  end

  defp normalize_config_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_config_keys(_other), do: %{}

  defp check_auth_config(nil, config), do: {:ok, config}
  defp check_auth_config(:bearer, _config), do: {:ok, %{}}
  defp check_auth_config(:custom, _config), do: {:ok, %{}}

  defp check_auth_config(:standard_webhooks, config) do
    with {:ok, tolerance} <- parse_optional_tolerance(config["timestamp_tolerance_seconds"]) do
      cleaned = if tolerance, do: %{"timestamp_tolerance_seconds" => tolerance}, else: %{}
      {:ok, cleaned}
    end
  end

  defp check_auth_config(:header_secret, config) do
    with {:ok, header} <- require_header(config["header"]) do
      {:ok, %{"header" => header}}
    end
  end

  defp check_auth_config(:hmac_sha256, config) do
    with {:ok, header} <- require_header(config["header"]),
         {:ok, prefix} <- parse_prefix(config["prefix"]),
         {:ok, encoding} <- parse_encoding(config["encoding"]),
         {:ok, ts_header} <- parse_optional_header(config["timestamp_header"]),
         {:ok, tolerance} <- parse_optional_tolerance(config["timestamp_tolerance_seconds"]) do
      cleaned =
        %{"header" => header, "prefix" => prefix, "encoding" => encoding}
        |> maybe_put("timestamp_header", ts_header)
        |> maybe_put("timestamp_tolerance_seconds", tolerance)

      {:ok, cleaned}
    end
  end

  defp check_auth_config(_other, config), do: {:ok, config}

  defp require_header(header) when is_binary(header) do
    trimmed = header |> String.trim() |> String.downcase()
    if trimmed == "", do: {:error, "header is required"}, else: {:ok, trimmed}
  end

  defp require_header(_other), do: {:error, "header is required"}

  defp parse_optional_header(nil), do: {:ok, nil}
  defp parse_optional_header(""), do: {:ok, nil}

  defp parse_optional_header(header) when is_binary(header) do
    trimmed = header |> String.trim() |> String.downcase()
    if trimmed == "", do: {:ok, nil}, else: {:ok, trimmed}
  end

  defp parse_optional_header(_other), do: {:error, "timestamp_header must be a string"}

  defp parse_prefix(nil), do: {:ok, ""}
  defp parse_prefix(prefix) when is_binary(prefix), do: {:ok, prefix}
  defp parse_prefix(_other), do: {:error, "prefix must be a string"}

  defp parse_encoding(nil), do: {:ok, "hex"}
  defp parse_encoding(""), do: {:ok, "hex"}
  defp parse_encoding("hex"), do: {:ok, "hex"}
  defp parse_encoding("base64"), do: {:ok, "base64"}
  defp parse_encoding(:hex), do: {:ok, "hex"}
  defp parse_encoding(:base64), do: {:ok, "base64"}
  defp parse_encoding(_other), do: {:error, "encoding must be hex or base64"}

  defp parse_optional_tolerance(nil), do: {:ok, nil}
  defp parse_optional_tolerance(""), do: {:ok, nil}

  defp parse_optional_tolerance(val) when is_integer(val) and val > 0, do: {:ok, val}

  defp parse_optional_tolerance(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, "timestamp_tolerance_seconds must be a positive integer"}
    end
  end

  defp parse_optional_tolerance(_other),
    do: {:error, "timestamp_tolerance_seconds must be a positive integer"}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
