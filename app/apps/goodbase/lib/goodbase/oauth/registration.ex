defmodule GoodBase.Oauth.Registration do
  @moduledoc """
  Bounded Dynamic Client Registration for public PKCE MCP clients.
  """

  import Ecto.Query

  alias Boruta.Ecto.Client
  alias GoodBase.Oauth
  alias GoodBase.Oauth.{Lifetimes, RateLimit}
  alias GoodBase.Repo
  alias Plug.Conn.Utils

  @doc """
  Register a public client after media, body, rate, and metadata checks.

  When `:conn` is given, `:client_ip` (a string) is required for the rate limit.
  """
  @spec register(map(), keyword()) :: {:ok, Client.t()} | {:error, atom(), String.t()}
  def register(params, opts \\ []) when is_map(params) do
    conn = Keyword.get(opts, :conn)
    client_ip = Keyword.get(opts, :client_ip)

    with :ok <- validate_content_type(conn),
         :ok <- validate_body_limit(conn),
         :ok <- validate_initial_access_token(conn),
         :ok <- hit_rate_limit(conn, client_ip),
         {:ok, attrs} <- client_attrs(params),
         {:ok, client} <- insert_client(attrs) do
      emit(:success, %{})
      {:ok, client}
    else
      {:error, :rate_limited, description} ->
        emit(:rate_limited, %{reason: :rate_limited})
        {:error, :rate_limited, description}

      {:error, error, description} ->
        emit(:rejected, %{reason: error})
        {:error, error, description}
    end
  end

  @doc """
  Redirect URIs allowed for dynamic registration: the upstream list, the user
  app's `extra_dcr_redirects`, and the deployment's `runtime_dcr_redirects`
  (`OAUTH_EXTRA_DCR_REDIRECTS`).
  """
  @spec redirect_allowlist() :: [String.t()]
  def redirect_allowlist do
    Keyword.get(oauth_env(), :dcr_redirect_allowlist, []) ++
      Keyword.get(oauth_env(), :extra_dcr_redirects, []) ++
      Keyword.get(oauth_env(), :runtime_dcr_redirects, [])
  end

  @doc """
  True when dynamic registration accepts any public `https` redirect URI, not
  only the allowlist: the `oauth:dcr_allow_any_https` app setting
  (`OAUTH_DCR_ALLOW_ANY_HTTPS`). Off by default.
  """
  @spec allow_any_https?() :: boolean()
  def allow_any_https?, do: GoodBase.Settings.get("oauth:dcr_allow_any_https") == true

  @doc "Expire unused dynamically registered clients older than the TTL."
  @spec prune_unused(DateTime.t()) :: non_neg_integer()
  def prune_unused(now \\ DateTime.utc_now(:second)) do
    cutoff = DateTime.add(now, -unused_ttl_seconds(), :second)
    {count, _} = Repo.delete_all(unused_dcr_query(cutoff))

    if count > 0 do
      :telemetry.execute([:goodbase, :oauth, :dcr, :pruned], %{count: count}, %{})
    end

    count
  end

  defp unused_dcr_query(cutoff) do
    from c in Client,
      where: fragment("? ->> 'identity_basis' = ?", c.metadata, "dcr"),
      where: c.inserted_at < ^cutoff,
      where:
        fragment(
          "NOT EXISTS (SELECT 1 FROM oauth_tokens t WHERE t.client_id::text = ?::text)",
          c.id
        ),
      where:
        fragment(
          "NOT EXISTS (SELECT 1 FROM oauth_consents g WHERE g.client_id::text = ?::text)",
          c.id
        )
  end

  defp validate_content_type(nil), do: :ok

  defp validate_content_type(conn) do
    case Plug.Conn.get_req_header(conn, "content-type") do
      [value | _] -> json_content_type_result(value)
      _ -> {:error, :invalid_request, "content-type must be application/json"}
    end
  end

  defp json_content_type_result(value) do
    if json_media_type?(value) do
      :ok
    else
      {:error, :invalid_request, "content-type must be application/json"}
    end
  end

  defp json_media_type?(value) do
    case Utils.content_type(value) do
      {:ok, "application", "json", _} -> true
      {:ok, "application", subtype, _} -> String.ends_with?(subtype, "+json")
      _ -> false
    end
  end

  defp validate_body_limit(nil), do: :ok

  defp validate_body_limit(conn) do
    body = conn.assigns[:raw_body] || ""

    if is_binary(body) and byte_size(body) <= body_limit() do
      :ok
    else
      {:error, :invalid_client_metadata, "request body exceeds the configured limit"}
    end
  end

  defp validate_initial_access_token(nil), do: :ok

  defp validate_initial_access_token(conn) do
    case configured_iat() do
      token when is_binary(token) and token != "" ->
        compare_iat(conn, token)

      _ ->
        :ok
    end
  end

  defp compare_iat(conn, expected) do
    if iat_match?(bearer_token(conn), String.trim(expected)) do
      :ok
    else
      {:error, :invalid_client, "initial access token is required"}
    end
  end

  # Keep the rules in step with the web app's bearer token reader, which Core
  # cannot call. Without a usable header the token is empty, which never matches.
  defp bearer_token(conn) do
    with [header] <- Plug.Conn.get_req_header(conn, "authorization"),
         [scheme, value] <- String.split(header, " ", parts: 2),
         "bearer" <- String.downcase(scheme) do
      String.trim(value)
    else
      _ -> ""
    end
  end

  defp iat_match?(presented, expected) do
    presented != "" and
      Plug.Crypto.secure_compare(iat_digest(presented), iat_digest(expected))
  end

  defp iat_digest(token) when is_binary(token) do
    :crypto.mac(:hmac, :sha256, iat_pepper(), token)
  end

  defp hit_rate_limit(nil, _client_ip), do: :ok

  defp hit_rate_limit(_conn, client_ip) when is_binary(client_ip) do
    case RateLimit.hit_dcr(client_ip) do
      :ok -> :ok
      {:error, :rate_limited} -> {:error, :rate_limited, "too many registration requests"}
    end
  end

  defp client_attrs(params) do
    redirect_uris = normalize_redirect_uris(params)

    cond do
      not has_redirect_uris?(params) ->
        {:error, :invalid_client_metadata, "redirect_uris is required"}

      redirect_uris == [] ->
        {:error, :invalid_client_metadata, "redirect_uris is required"}

      length(redirect_uris) > max_redirects() ->
        {:error, :invalid_client_metadata, "too many redirect_uris"}

      Enum.any?(redirect_uris, &(byte_size(&1) > max_redirect_uri_length())) ->
        {:error, :invalid_client_metadata, "redirect_uri exceeds the configured length"}

      (rejected = Enum.find(redirect_uris, &(not Oauth.allowed_redirect_uri?(&1)))) != nil ->
        {:error, :invalid_redirect_uri, "redirect_uri is not allowed: #{rejected}"}

      true ->
        build_attrs(params, redirect_uris)
    end
  end

  defp build_attrs(params, redirect_uris) do
    name = client_name(params)

    if byte_size(name) > max_client_name_length() do
      {:error, :invalid_client_metadata, "client_name exceeds the configured length"}
    else
      {:ok,
       %{
         name: name,
         confidential: false,
         pkce: true,
         public_refresh_token: true,
         public_revoke: true,
         redirect_uris: redirect_uris,
         authorize_scope: false,
         supported_grant_types: Oauth.public_grant_types(),
         metadata: %{"identity_basis" => "dcr"}
       }}
    end
  end

  defp insert_client(attrs) do
    attrs = Map.merge(attrs, Lifetimes.client_attrs())

    case %Client{} |> Client.create_changeset(attrs) |> Repo.insert() do
      {:ok, client} ->
        {:ok, client}

      {:error, changeset} ->
        {:error, :invalid_client_metadata, changeset_error(changeset)}
    end
  end

  defp emit(result, meta) do
    metadata =
      %{result: dcr_result_class(result), reason: Map.get(meta, :reason)}

    :telemetry.execute([:goodbase, :oauth, :dcr], %{count: 1}, metadata)
    :ok
  end

  defp dcr_result_class(:success), do: :ok
  defp dcr_result_class(_rejected_or_limited), do: :client_error

  defp has_redirect_uris?(params) do
    Map.has_key?(params, "redirect_uris") or Map.has_key?(params, :redirect_uris)
  end

  defp normalize_redirect_uris(params) do
    params
    |> Map.get("redirect_uris", Map.get(params, :redirect_uris, []))
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
  end

  defp client_name(params) do
    case params["client_name"] || params[:client_name] do
      name when is_binary(name) and byte_size(name) > 0 -> name
      _ -> "MCP public client"
    end
  end

  defp changeset_error(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, messages} ->
      "#{field} #{Enum.join(messages, ", ")}"
    end)
  end

  defp oauth_env, do: Application.fetch_env!(:goodbase, GoodBase.Oauth)
  defp body_limit, do: Keyword.get(oauth_env(), :dcr_body_limit, 16_384)
  defp max_client_name_length, do: Keyword.get(oauth_env(), :dcr_max_client_name_length, 128)
  defp max_redirects, do: Keyword.get(oauth_env(), :dcr_max_redirects, 8)
  defp max_redirect_uri_length, do: Keyword.get(oauth_env(), :dcr_max_redirect_uri_length, 512)
  defp unused_ttl_seconds, do: Keyword.get(oauth_env(), :dcr_unused_ttl_seconds, 1_209_600)
  defp configured_iat, do: Keyword.get(oauth_env(), :dcr_initial_access_token)

  defp iat_pepper, do: RateLimit.pepper()
end
