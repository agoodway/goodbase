defmodule GoodBase.Webhooks.Sender do
  @moduledoc """
  One HTTP attempt: checks the endpoint's URL with
  `GoodBase.Webhooks.UrlGuard`, then POSTs the event's stored body, signed
  per Standard Webhooks, to the address the guard approved.

  `GoodBase.Outbound.request_options/3` pins the request to that address, so a
  DNS answer that changed after the check cannot redirect it. Redirects are
  not followed and Req does not retry.

  Timeouts come from `config :goodbase_webhooks, GoodBase.Webhooks`,
  `connect_timeout:` (5,000 ms) and `receive_timeout:` (15,000 ms).
  """

  alias GoodBase.Outbound
  alias GoodBase.Webhooks.{Endpoint, Event, Signature, UrlGuard}

  @body_limit 4096

  @type result :: %{
          status_code: non_neg_integer() | nil,
          duration_ms: non_neg_integer(),
          error: String.t() | nil,
          response_body: String.t() | nil,
          retry_after: String.t() | nil
        }

  @doc "Sends `event` to `endpoint` once. Never raises for a network or HTTP failure."
  @spec send(Endpoint.t(), Event.t(), DateTime.t()) :: result()
  def send(%Endpoint{} = endpoint, %Event{} = event, now \\ DateTime.utc_now()) do
    started = System.monotonic_time()

    result =
      case UrlGuard.check(endpoint.url) do
        {:ok, checked} -> post(checked, endpoint, event, now)
        {:error, :address_not_allowed} -> failure("address_not_allowed")
        {:error, reason} -> failure("url_refused: #{reason}")
      end

    duration = System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)
    Map.put(result, :duration_ms, duration)
  end

  @doc "The secrets that sign at `now`: the current one, and the previous one until it expires."
  @spec secrets(Endpoint.t(), DateTime.t()) :: [String.t()]
  def secrets(%Endpoint{} = endpoint, now) do
    previous =
      if endpoint.previous_secret && endpoint.previous_secret_expires_at &&
           DateTime.after?(endpoint.previous_secret_expires_at, now),
         do: [endpoint.previous_secret],
         else: []

    [endpoint.secret | previous]
  end

  defp auth_header(endpoint) do
    if Endpoint.auth?(endpoint),
      do: [{String.downcase(endpoint.auth_header), endpoint.auth_value}],
      else: []
  end

  defp post(%{uri: uri, address: address}, endpoint, event, now) do
    timestamp = DateTime.to_unix(now)

    headers = [
      {"content-type", "application/json"},
      {"user-agent", "#{GoodBaseWeb.Brand.name()}-Webhooks/1.0"},
      {"webhook-id", event.id},
      {"webhook-timestamp", Integer.to_string(timestamp)},
      {"webhook-signature",
       Signature.header(secrets(endpoint, now), event.id, timestamp, event.body)}
      | auth_header(endpoint)
    ]

    request =
      uri
      |> Outbound.request_options(address,
        headers: headers,
        connect_timeout: config(:connect_timeout, 5_000)
      )
      |> Keyword.merge(
        method: :post,
        body: event.body,
        receive_timeout: config(:receive_timeout, 15_000),
        decode_body: false,
        compressed: false
      )

    case Req.request(request) do
      {:ok, %Req.Response{} = response} ->
        %{
          status_code: response.status,
          error: nil,
          response_body: truncate(response.body),
          retry_after: List.first(Req.Response.get_header(response, "retry-after"))
        }

      {:error, exception} ->
        failure(Exception.message(exception))
    end
  end

  defp failure(error),
    do: %{status_code: nil, error: error, response_body: nil, retry_after: nil}

  # Stored as text: cut to the limit, keep it valid UTF-8 and free of NULs.
  defp truncate(body) when is_binary(body) and body != "" do
    body
    |> binary_part(0, min(byte_size(body), @body_limit))
    |> String.replace_invalid()
    |> String.replace(<<0>>, "")
  end

  defp truncate(_body), do: nil

  defp config(key, default) do
    :goodbase_webhooks
    |> Application.get_env(GoodBase.Webhooks, [])
    |> Keyword.get(key, default)
  end
end
