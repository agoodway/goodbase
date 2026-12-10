defmodule GoodBase.Webhooks.Vault do
  @moduledoc """
  The Cloak vault that encrypts endpoint signing secrets.

  Ciphers configured with `config :goodbase_webhooks, GoodBase.Webhooks.Vault,
  ciphers: [...]` win; dev and test set fixed keys there. Without them the
  vault reads `WEBHOOKS_CLOAK_KEY`, a base64-encoded 32-byte key, when it
  starts, and `WEBHOOKS_CLOAK_KEY_PREVIOUS` while a key rotation is under way.
  Each key's tag comes from a hash of the key, so the two never share one.

  When webhooks is on (`GoodBase.Webhooks.Permissions` in the permission
  catalog) and there is no key, the vault refuses to start, so a release never
  runs without one. When webhooks is off it starts without ciphers; every
  encryption then raises, so a secret is never stored in plain text.

  To rotate the key, move the current key to `WEBHOOKS_CLOAK_KEY_PREVIOUS`,
  set a new `WEBHOOKS_CLOAK_KEY`, deploy, run
  `GoodBase.Webhooks.Release.reencrypt/0`, then unset the previous key.
  """
  use Cloak.Vault, otp_app: :goodbase_webhooks

  alias GoodBase.Authorization.Catalog
  alias GoodBase.Webhooks.Inbound.Catalog, as: InboundCatalog

  @env "WEBHOOKS_CLOAK_KEY"
  @previous_env "WEBHOOKS_CLOAK_KEY_PREVIOUS"

  @impl GenServer
  def init(config) do
    cond do
      config[:ciphers] ->
        {:ok, config}

      key = env(@env) ->
        previous = if encoded = env(@previous_env), do: [previous: cipher(@previous_env, encoded)]
        {:ok, Keyword.put(config, :ciphers, [default: cipher(@env, key)] ++ (previous || []))}

      webhooks_enabled?() ->
        raise "#{@env} is not set. Webhooks is on, so its signing secrets need a key: " <>
                "set #{@env} to a base64-encoded 32-byte value (`openssl rand -base64 32`)."

      true ->
        {:ok, config}
    end
  end

  defp webhooks_enabled? do
    features = Catalog.features()

    GoodBase.Webhooks.Permissions in features or
      GoodBase.Webhooks.Inbound.Permissions in features or
      InboundCatalog.handlers() != []
  end

  # An unset or blank variable is nil.
  defp env(name) do
    case name |> System.get_env("") |> String.trim() do
      "" -> nil
      value -> value
    end
  end

  defp cipher(name, encoded) do
    case Base.decode64(encoded) do
      {:ok, key} when byte_size(key) == 32 ->
        {Cloak.Ciphers.AES.GCM, tag: tag(key), key: key, iv_length: 12}

      _other ->
        raise "#{name} must be a base64-encoded 32-byte value (`openssl rand -base64 32`)."
    end
  end

  defp tag(key) do
    "AES.GCM." <> (:crypto.hash(:sha256, key) |> Base.encode16(case: :lower) |> binary_part(0, 8))
  end
end
