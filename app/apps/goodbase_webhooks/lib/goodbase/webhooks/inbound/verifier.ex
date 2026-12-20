defmodule GoodBase.Webhooks.Inbound.Verifier do
  @moduledoc """
  Dispatches inbound webhook authentication and signature verification to one
  of the built-in verifiers (`:standard_webhooks`, `:hmac_sha256`, `:bearer`,
  `:header_secret`) or to a handler's custom `verify/3` callback.
  """

  alias GoodBase.Webhooks.Inbound.Endpoint
  alias GoodBase.Webhooks.Inbound.Verifiers.{Bearer, HeaderSecret, HmacSha256, StandardWebhooks}

  @type metadata :: %{
          optional(:external_id) => String.t() | nil,
          optional(:event_type) => String.t() | nil
        }

  @doc """
  Verifies `conn` and exact `raw_body` against `endpoint`'s active secrets
  (current plus unexpired previous). Returns `{:ok, metadata}` or
  `{:error, reason}`.
  """
  @spec verify(Endpoint.t(), module(), Plug.Conn.t(), binary(), keyword()) ::
          {:ok, metadata()} | {:error, atom()}
  def verify(%Endpoint{} = endpoint, handler, %Plug.Conn{} = conn, raw_body, opts \\ [])
      when is_binary(raw_body) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    secrets = Endpoint.active_secrets(endpoint, now)
    config = endpoint.auth_config || %{}

    case endpoint.auth_type do
      :standard_webhooks ->
        StandardWebhooks.verify(conn, raw_body, secrets, config, now)

      :hmac_sha256 ->
        HmacSha256.verify(conn, raw_body, secrets, config, now)

      :bearer ->
        Bearer.verify(conn, secrets)

      :header_secret ->
        HeaderSecret.verify(conn, secrets, config)

      :custom ->
        verify_custom(handler, conn, raw_body, secrets)
    end
  end

  defp verify_custom(handler, conn, raw_body, secrets) do
    case handler.verify(conn, raw_body, secrets) do
      :ok -> {:ok, %{}}
      {:ok, meta} when is_map(meta) -> {:ok, meta}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, _reason} -> {:error, :custom_rejected}
      _other -> {:error, :custom_rejected}
    end
  end
end
