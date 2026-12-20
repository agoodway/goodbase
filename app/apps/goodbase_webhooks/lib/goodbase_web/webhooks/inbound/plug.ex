defmodule GoodBaseWeb.Webhooks.Inbound.Plug do
  @moduledoc """
  Public HTTP ingestion plug for `POST /webhooks/in/:token`.

  Mount by setting:

      config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug

  Rate-limits by IP and endpoint, validates body size, looks up the endpoint
  by its opaque `whin_...` token, verifies authenticity against exact raw
  bytes, invokes optional `handle_challenge/3` and `extract_metadata/2`
  hooks, strips sensitive headers, and persists + enqueues accepted events in
  one transaction with atomic `(endpoint_id, external_id)` deduplication.
  Rejected requests never write to Postgres and emit telemetry only.
  """
  @behaviour Plug

  import Plug.Conn

  alias GoodBase.RateLimit
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.{Authority, Catalog, Endpoint, Verifier}
  alias GoodBase.Webhooks.Plugin
  alias GoodBaseWeb.ClientIP

  @default_ip_rate_limit [scale: 60_000, limit: 300]
  @default_endpoint_rate_limit [scale: 60_000, limit: 120]
  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    with :ok <- check_ip_rate_limit(conn),
         :ok <- check_installation(),
         :ok <- check_body_size(conn),
         {:ok, token} <- extract_token(conn),
         {:ok, endpoint} <- fetch_enabled_endpoint(token),
         {:ok, handler} <- fetch_handler(endpoint),
         :ok <- check_endpoint_rate_limit(endpoint),
         {:ok, endpoint} <- capture(endpoint),
         raw_body = conn.assigns[:raw_body] || "",
         {:ok, verifier_meta} <- verify_request(endpoint, handler, conn, raw_body),
         {:ok, payload} <- decode_payload(conn, raw_body, endpoint),
         :continue <- run_challenge(conn, handler, endpoint, raw_body, payload),
         {:ok, metadata} <- merge_metadata(endpoint, verifier_meta, handler, conn, payload) do
      case Inbound.record_event(endpoint, %{
             external_id: metadata.external_id,
             event_type: metadata.event_type,
             raw_body: raw_body,
             headers: conn.req_headers
           }) do
        {:ok, :duplicate} ->
          emit(:duplicate, %{
            account_id: endpoint.account_id,
            endpoint_id: endpoint.id,
            handler: endpoint.handler,
            external_id: metadata.external_id
          })

          json_resp(conn, 200, %{"status" => "duplicate"})

        {:ok, event} ->
          emit(:received, %{
            account_id: endpoint.account_id,
            endpoint_id: endpoint.id,
            event_id: event.id,
            handler: endpoint.handler,
            event_type: event.event_type,
            external_id: event.external_id
          })

          json_resp(conn, 200, %{"id" => event.id, "status" => "accepted"})

        {:error, reason} when reason in [:endpoint_changed, :unavailable] ->
          emit(:rejected, %{
            account_id: endpoint.account_id,
            endpoint_id: endpoint.id,
            handler: endpoint.handler,
            reason: reason,
            status: 503
          })

          reject_resp(conn, 503, %{})
      end
    else
      {:challenge_responded, conn} ->
        conn

      {:reject, status, reason, meta} ->
        emit(
          :rejected,
          Map.merge(%{endpoint_id: nil, handler: nil, reason: reason, status: status}, meta)
        )

        reject_resp(conn, status, meta)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      emit(:rejected, %{endpoint_id: nil, handler: nil, reason: :unavailable, status: 503})
      reject_resp(conn, 503, %{})
  end

  defp check_installation do
    if Plugin.available?(), do: :ok, else: {:reject, 503, :unavailable, %{}}
  end

  defp check_ip_rate_limit(conn) do
    case ClientIP.from_conn(conn) do
      ip when is_binary(ip) and ip != "" ->
        case RateLimit.check(:inbound_webhook_ip, ip, @default_ip_rate_limit) do
          {:allow, _count} ->
            :ok

          {:deny, retry_after_ms} ->
            {:reject, 429, :rate_limited_ip,
             %{retry_after: RateLimit.retry_after_seconds(retry_after_ms)}}
        end

      _ ->
        :ok
    end
  end

  defp check_body_size(%{assigns: %{raw_body_too_large: true}}),
    do: {:reject, 413, :payload_too_large, %{}}

  defp check_body_size(_conn), do: :ok

  defp extract_token(%{path_info: ["webhooks", "in", token]}) when token != "",
    do: {:ok, token}

  defp extract_token(_conn), do: {:reject, 404, :unknown_endpoint, %{}}

  defp fetch_enabled_endpoint(token) do
    case Inbound.get_endpoint_by_token(token) do
      nil ->
        {:reject, 404, :unknown_endpoint, %{}}

      %Endpoint{enabled: false} = ep ->
        {:reject, 404, :endpoint_disabled,
         %{account_id: ep.account_id, endpoint_id: ep.id, handler: ep.handler}}

      %Endpoint{} = ep ->
        {:ok, ep}
    end
  end

  defp fetch_handler(%Endpoint{handler: key} = ep) do
    target_scope = if is_nil(ep.account_id), do: :installation, else: :account

    case Catalog.fetch_for_scope(key, target_scope) do
      {:ok, handler} ->
        {:ok, handler}

      {:error, :unknown} ->
        {:reject, 404, :unknown_handler,
         %{account_id: ep.account_id, endpoint_id: ep.id, handler: key}}

      {:error, :ineligible} ->
        {:reject, 404, :ineligible_handler,
         %{account_id: ep.account_id, endpoint_id: ep.id, handler: key}}
    end
  end

  defp check_endpoint_rate_limit(%Endpoint{} = ep) do
    opts = Keyword.put(@default_endpoint_rate_limit, :account_id, ep.account_id)

    case RateLimit.check(:inbound_webhook_endpoint, ep.id, opts) do
      {:allow, _count} ->
        :ok

      {:deny, retry_after_ms} ->
        {:reject, 429, :rate_limited_endpoint,
         %{
           account_id: ep.account_id,
           endpoint_id: ep.id,
           handler: ep.handler,
           retry_after: RateLimit.retry_after_seconds(retry_after_ms)
         }}
    end
  end

  defp capture(endpoint) do
    case Authority.capture(endpoint) do
      {:ok, ep} -> {:ok, ep}
      {:error, :unavailable} -> reject(endpoint, 503, :unavailable)
      {:error, :stale_binding} -> reject(endpoint, 404, :inactive)
    end
  end

  defp reject(endpoint, status, reason) do
    {:reject, status, reason,
     %{account_id: endpoint.account_id, endpoint_id: endpoint.id, handler: endpoint.handler}}
  end

  defp verify_request(endpoint, handler, conn, raw_body) do
    case Verifier.verify(endpoint, handler, conn, raw_body) do
      {:ok, meta} ->
        {:ok, meta}

      {:error, reason} ->
        reason =
          if endpoint.auth_type == :custom and endpoint.plugin_id,
            do: :custom_rejected,
            else: reason

        reject(endpoint, 401, reason)
    end
  catch
    _, _ -> reject(endpoint, 401, :custom_rejected)
  end

  defp decode_payload(conn, raw_body, endpoint) do
    if json_content_type?(conn) do
      case Jason.decode(raw_body) do
        {:ok, decoded} when is_map(decoded) or is_list(decoded) ->
          {:ok, decoded}

        _other ->
          {:reject, 400, :invalid_json,
           %{account_id: endpoint.account_id, endpoint_id: endpoint.id, handler: endpoint.handler}}
      end
    else
      {:ok, nil}
    end
  end

  defp json_content_type?(conn) do
    case get_req_header(conn, "content-type") do
      [value | _] -> String.contains?(String.downcase(value), "json")
      [] -> false
    end
  end

  defp run_challenge(conn, handler, endpoint, raw_body, payload) do
    case handler.handle_challenge(conn, raw_body, payload) do
      :continue ->
        :continue

      {:respond, status, headers, body} when is_integer(status) and is_binary(body) ->
        if Inbound.confirm_challenge(endpoint) == {:ok, :ok} do
          send_challenge(conn, endpoint, status, headers, body)
        else
          reject(endpoint, 503, :endpoint_changed)
        end
    end
  catch
    _, _ -> reject(endpoint, 503, :challenge_failed)
  end

  defp send_challenge(conn, endpoint, status, headers, body) do
    emit(:challenge, %{
      account_id: endpoint.account_id,
      endpoint_id: endpoint.id,
      handler: endpoint.handler,
      status: status
    })

    conn =
      conn
      |> put_challenge_headers(headers)
      |> send_challenge_resp(status, headers, body)
      |> halt()

    {:challenge_responded, conn}
  end

  defp put_challenge_headers(conn, headers) do
    conn = put_resp_header(conn, "x-content-type-options", "nosniff")

    Enum.reduce(headers, conn, fn {k, v}, acc ->
      case String.downcase(k) do
        "content-type" -> acc
        "x-content-type-options" -> acc
        header -> put_resp_header(acc, header, v)
      end
    end)
  end

  defp send_challenge_resp(conn, status, headers, body) do
    case challenge_media_type(headers) do
      "application/json" ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, body)

      _ ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(status, body)
    end
  end

  defp challenge_media_type(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == "content-type" and is_binary(v) do
        v |> String.split(";", parts: 2) |> List.first() |> String.trim() |> String.downcase()
      end
    end)
  end

  defp merge_metadata(endpoint, verifier_meta, handler, conn, payload) do
    case handler.extract_metadata(conn, payload) do
      handler_meta when is_map(handler_meta) ->
        merged(endpoint, handler_meta, verifier_meta, payload)

      _ ->
        reject(endpoint, 400, :invalid_payload)
    end
  catch
    _, _ -> reject(endpoint, 400, :invalid_payload)
  end

  defp merged(endpoint, handler_meta, verifier_meta, payload) do
    external_id =
      non_blank(Map.get(handler_meta, :external_id)) ||
        non_blank(Map.get(verifier_meta, :external_id))

    event_type =
      non_blank(Map.get(handler_meta, :event_type)) ||
        non_blank(Map.get(verifier_meta, :event_type)) ||
        default_event_type(endpoint, payload)

    {:ok, %{external_id: external_id, event_type: event_type}}
  end

  defp default_event_type(%Endpoint{auth_type: :standard_webhooks}, %{"type" => type}),
    do: non_blank(type)

  defp default_event_type(_endpoint, _payload), do: nil

  defp non_blank(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_other), do: nil

  defp emit(name, metadata) do
    clean = Map.drop(metadata, [:retry_after])
    :telemetry.execute([:goodbase_webhooks, :inbound, name], %{count: 1}, clean)
  end

  defp reject_resp(conn, 429, %{retry_after: seconds}) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(seconds))
    |> json_resp(429, %{"error" => "rate_limited"})
  end

  defp reject_resp(conn, 503, _meta) do
    conn |> put_resp_header("retry-after", "1") |> json_resp(503, %{"error" => "retry"})
  end

  defp reject_resp(conn, status, _meta) do
    error =
      case status do
        400 -> "invalid_payload"
        401 -> "unauthorized"
        404 -> "not_found"
        413 -> "payload_too_large"
        _ -> "rejected"
      end

    json_resp(conn, status, %{"error" => error})
  end

  defp json_resp(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end
end
