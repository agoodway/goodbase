defmodule GoodBase.Notifications.APNs do
  @moduledoc "Token-authenticated APNs provider. See `docs/features/notifications.md#apple-push-notifications` for configuration."
  require Logger

  alias GoodBase.Cache
  alias GoodBase.Notifications.PushDevice

  @hosts %{production: "api.push.apple.com", sandbox: "api.sandbox.push.apple.com"}

  @doc "Absent configuration disables registration and delivery."
  @spec config() :: {:ok, keyword()} | {:error, :not_found}
  def config do
    case Application.get_env(:goodbase, __MODULE__, []) do
      [] -> {:error, :not_found}
      opts -> {:ok, opts}
    end
  end

  @doc "Reject incomplete configuration or a key that cannot sign an ES256 token at boot."
  @spec validate!() :: :ok
  def validate! do
    with {:ok, opts} <- config(),
         true <- Map.has_key?(@hosts, opts[:environment]),
         true <- Enum.all?([:team_id, :key_id, :topic], &present?(opts[&1])),
         true <- valid_key?(opts) do
      :ok
    else
      _ ->
        raise ArgumentError,
              "APNs requires a topic, environment, team ID, key ID and P-256 private key"
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp valid_key?(opts) do
    is_binary(sign(opts))
  rescue
    _ -> false
  end

  @doc "Sends one alert. PgFlow, not the HTTP client, handles transient failures."
  @spec deliver(PushDevice.t(), map(), keyword()) ::
          :ok | :invalid_token | :stale_rejection | :retry
  def deliver(device, payload, opts) do
    host = Map.fetch!(@hosts, opts[:environment])
    url = "https://#{host}/3/device/#{device.token}"

    headers = [
      {"authorization", "bearer " <> provider_token(opts)},
      {"apns-topic", opts[:topic]},
      {"apns-push-type", "alert"},
      {"apns-priority", "10"},
      {"apns-expiration", "0"},
      {"apns-id", payload.notification_id},
      {"apns-collapse-id", payload.notification_id}
    ]

    request = Req.new(Keyword.get(opts, :req_options, []))

    Req.post(request,
      url: url,
      headers: headers,
      json: payload,
      connect_options: [protocols: [:http2], timeout: 5_000],
      receive_timeout: 10_000,
      retry: false,
      redirect: false
    )
    |> outcome(device)
  end

  defp outcome({:ok, %{status: 200}}, _), do: :ok

  # APNs can omit Content-Type on a JSON rejection.
  defp outcome({:ok, %{body: body} = response}, device) when is_binary(body) do
    decoded =
      case Jason.decode(body) do
        {:ok, %{} = data} -> data
        _ -> %{}
      end

    outcome({:ok, %{response | body: decoded}}, device)
  end

  defp outcome({:ok, %{status: 410, body: %{"timestamp" => timestamp}}}, device)
       when is_integer(timestamp) do
    if timestamp < DateTime.to_unix(device.updated_at, :millisecond),
      do: :stale_rejection,
      else: :invalid_token
  end

  defp outcome({:ok, %{status: 410}}, _), do: :invalid_token

  defp outcome({:ok, %{status: 400, body: %{"reason" => reason}}}, _)
       when reason in ["BadDeviceToken", "DeviceTokenNotForTopic"], do: :invalid_token

  defp outcome({:ok, %{status: status}}, _) do
    Logger.warning("APNs delivery rejected status=#{status}")
    if status in [408, 429] or status >= 500, do: :retry, else: :ok
  end

  defp outcome({:error, _}, _), do: :retry

  # Apple limits how often a connection may switch provider tokens. Tokens expire in an hour.
  defp provider_token(opts) do
    key = {__MODULE__, opts[:team_id], opts[:key_id], :crypto.hash(:sha256, opts[:private_key])}
    Cache.read_through(key, fn -> sign(opts) end, ttl: :timer.minutes(50))
  end

  defp sign(opts) do
    jwk = JOSE.JWK.from_pem(opts[:private_key])
    {_, %{"crv" => "P-256"}} = JOSE.JWK.to_public_map(jwk)
    header = %{"alg" => "ES256", "kid" => opts[:key_id]}
    claims = %{"iss" => opts[:team_id], "iat" => System.system_time(:second)}
    {_, token} = jwk |> JOSE.JWT.sign(header, claims) |> JOSE.JWS.compact()
    token
  end
end
