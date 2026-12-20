defmodule GoodBase.Webhooks.Signature do
  @moduledoc """
  Standard Webhooks signatures (https://www.standardwebhooks.com).

  The signed content is `"<webhook-id>.<webhook-timestamp>.<body>"`, the key
  is the base64 part of a `whsec_` secret, and the `webhook-signature`
  header holds one `v1,<base64 HMAC-SHA256>` per secret, separated by
  spaces. During a rotation both the current and the previous secret sign.
  """

  @doc "The `webhook-signature` header for `body`, signed with each of `secrets`."
  @spec header([String.t()], String.t(), integer(), binary()) :: String.t()
  def header(secrets, id, timestamp, body) when is_list(secrets) do
    Enum.map_join(secrets, " ", &("v1," <> sign(&1, id, timestamp, body)))
  end

  @doc "True when one of the header's `v1` signatures matches `secret`."
  @spec verify(String.t(), String.t(), String.t(), integer(), binary()) :: boolean()
  def verify(header, secret, id, timestamp, body) do
    expected = sign(secret, id, timestamp, body)

    header
    |> String.split(" ", trim: true)
    |> Enum.any?(fn
      "v1," <> signature -> Plug.Crypto.secure_compare(signature, expected)
      _other -> false
    end)
  end

  defp sign("whsec_" <> encoded, id, timestamp, body) do
    :hmac
    |> :crypto.mac(:sha256, Base.decode64!(encoded), "#{id}.#{timestamp}.#{body}")
    |> Base.encode64()
  end
end
