defmodule GoodBase.Vault.Encrypted.Map do
  @moduledoc """
  An Ecto type for a map stored encrypted in a vault namespace:

      field :credentials, GoodBase.Vault.Encrypted.Map,
        namespace: "integrations.credentials",
        redact: true

  The map is encoded as JSON with `Jason`, then encrypted like
  `GoodBase.Vault.Encrypted.Binary`, into a `:binary` (`bytea`) column.
  Loading decrypts and decodes it, so keys read back as strings, as with
  Ecto's `:map` type. Dumping raises when the namespace has no active key,
  so a value is never stored in plain text.
  """
  use Ecto.ParameterizedType

  alias GoodBase.Vault
  alias GoodBase.Vault.Encrypted.Binary

  @impl true
  def init(opts), do: Binary.init(opts)

  @impl true
  def type(_params), do: :binary

  @impl true
  def cast(nil, _params), do: {:ok, nil}
  def cast(value, _params) when is_map(value), do: {:ok, value}
  def cast(_value, _params), do: :error

  @impl true
  def dump(nil, _dumper, _params), do: {:ok, nil}

  def dump(value, _dumper, %{namespace: namespace}) when is_map(value),
    do: {:ok, Vault.encrypt!(namespace, Jason.encode!(value))}

  def dump(_value, _dumper, _params), do: :error

  @impl true
  def load(nil, _loader, _params), do: {:ok, nil}

  def load(value, _loader, %{namespace: namespace}) when is_binary(value),
    do: {:ok, namespace |> Vault.decrypt!(value) |> Jason.decode!()}

  def load(_value, _loader, _params), do: :error

  @impl true
  def embed_as(_format, _params), do: :dump

  @impl true
  def equal?(a, b, _params), do: a == b
end
