defmodule GoodBase.Vault.Encrypted.Binary do
  @moduledoc """
  An Ecto type for a binary stored encrypted in a vault namespace:

      field :secret, GoodBase.Vault.Encrypted.Binary,
        namespace: "webhooks.signing_secrets",
        redact: true

  The column is `:binary` (`bytea`). Dumping encrypts with the namespace's
  active key and raises when it has none, so a value is never stored in
  plain text. Loading decrypts with the key the stored value's tag names and
  raises when the keyring has no such key. `nil` is stored and read as `nil`.

  The namespace must be a valid ID (see `GoodBase.Vault.Namespace.valid_id?/1`)
  when the schema compiles; it is looked up only when a value is dumped or
  loaded.
  """
  use Ecto.ParameterizedType

  alias GoodBase.Vault
  alias GoodBase.Vault.Namespace

  @impl true
  def init(opts) do
    namespace = Keyword.get(opts, :namespace)

    unless Namespace.valid_id?(namespace) do
      raise ArgumentError,
            "the encrypted field #{inspect(opts[:schema])}.#{opts[:field]} needs a " <>
              "valid vault `namespace:` option, such as \"my_app.secrets\", got: #{inspect(namespace)}"
    end

    %{namespace: namespace}
  end

  @impl true
  def type(_params), do: :binary

  @impl true
  def cast(nil, _params), do: {:ok, nil}
  def cast(value, _params) when is_binary(value), do: {:ok, value}
  def cast(_value, _params), do: :error

  @impl true
  def dump(nil, _dumper, _params), do: {:ok, nil}

  def dump(value, _dumper, %{namespace: namespace}) when is_binary(value),
    do: {:ok, Vault.encrypt!(namespace, value)}

  def dump(_value, _dumper, _params), do: :error

  @impl true
  def load(nil, _loader, _params), do: {:ok, nil}

  def load(value, _loader, %{namespace: namespace}) when is_binary(value),
    do: {:ok, Vault.decrypt!(namespace, value)}

  def load(_value, _loader, _params), do: :error

  @impl true
  def embed_as(_format, _params), do: :dump

  @impl true
  def equal?(a, b, _params), do: a == b
end
