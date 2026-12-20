defmodule GoodBase.EnvCiphers do
  @moduledoc """
  Builds Cloak cipher configuration from environment variables.

  Each variable holds a base64-encoded 32-byte AES-GCM key. A cipher's tag is
  stored with every value it encrypts, so the tag format (`AES.GCM.` plus the
  first 8 hex characters of the key's SHA-256) must never change.

  Core has no Cloak dependency; the cipher module is only a name in the tuple.
  """

  @doc """
  Returns `[default: cipher]`, plus `previous: cipher` while `previous_env` is
  set, or `:error` when `env` is unset or blank.

  Raises when a set variable is not a base64-encoded 32-byte value. The
  message names the variable and never includes its value.
  """
  @spec fetch(String.t(), String.t()) :: {:ok, keyword()} | :error
  def fetch(env, previous_env) do
    case read(env) do
      nil ->
        :error

      key ->
        previous =
          case read(previous_env) do
            nil -> []
            encoded -> [previous: cipher(previous_env, encoded)]
          end

        {:ok, [default: cipher(env, key)] ++ previous}
    end
  end

  defp read(name) do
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
