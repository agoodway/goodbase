defmodule GoodBase.Storage.Backends.S3 do
  @moduledoc """
  S3-compatible cloud storage backend built on `ExAws.S3` and `ExAws.Request.Req`.

  Supports AWS S3, Cloudflare R2, Tigris, and custom S3-compatible endpoints.
  Unlike stock `Waffle.Storage.S3`, it:

    * passes an explicit per-call `ExAws.Config` map instead of mutating global env;
    * omits `x-amz-acl` unless an ACL is explicitly configured (required for R2
      and modern AWS S3 buckets with ACLs disabled);
    * derives unsigned public URLs from `public_url` or the configured endpoint
      rather than hardcoding `s3.amazonaws.com`.
  """

  alias ExAws.Request.Url
  alias ExAws.S3
  alias ExAws.S3.Upload
  alias GoodBase.Storage.Config

  # Single PUT for objects up to 5 MiB; multipart upload above that.
  @multipart_threshold_bytes 5 * 1024 * 1024

  @doc "Uploads `binary` to `key` in `config.bucket`."
  @spec put_binary(Config.t(), String.t(), binary(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def put_binary(%Config{} = config, key, binary, opts \\ []) when is_binary(binary) do
    with {:ok, overrides} <- Config.ex_aws_overrides(config),
         s3_opts = build_put_opts(config, opts),
         {:ok, response} <-
           config.bucket
           |> S3.put_object(key, binary, s3_opts)
           |> ExAws.request(overrides) do
      {:ok,
       %{
         byte_size: byte_size(binary),
         content_type: Keyword.get(opts, :content_type, "application/octet-stream"),
         etag: extract_header(response, "etag") |> strip_quotes()
       }}
    end
  end

  @doc "Uploads the local file at `path` to `key` (single PUT up to 5 MiB, multipart above)."
  @spec put_file(Config.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def put_file(%Config{} = config, key, path, opts \\ []) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path) do
      upload_file_by_size(config, key, path, size, opts)
    end
  end

  defp upload_file_by_size(config, key, path, size, opts)
       when size <= @multipart_threshold_bytes do
    with {:ok, binary} <- File.read(path) do
      put_binary(config, key, binary, opts)
    end
  end

  defp upload_file_by_size(config, key, path, size, opts) do
    upload_multipart(config, key, path, size, opts)
  end

  @doc "Uploads an Elixir stream to `key` using multipart upload."
  @spec put_stream(Config.t(), String.t(), Enumerable.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def put_stream(%Config{} = config, key, stream, opts \\ []) do
    with {:ok, overrides} <- Config.ex_aws_overrides(config),
         s3_opts = build_put_opts(config, opts),
         {:ok, response} <-
           stream
           |> S3.upload(config.bucket, key, s3_opts)
           |> ExAws.request(overrides) do
      {:ok,
       %{
         byte_size: Keyword.get(opts, :byte_size, 0),
         content_type: Keyword.get(opts, :content_type, "application/octet-stream"),
         etag: extract_header(response, "etag") |> strip_quotes()
       }}
    end
  end

  @doc "Checks object existence and returns `%{byte_size, content_type, etag}`."
  @spec head(Config.t(), String.t()) :: {:ok, map()} | {:error, :not_found | term()}
  def head(%Config{} = config, key) do
    with {:ok, overrides} <- Config.ex_aws_overrides(config) do
      case config.bucket |> S3.head_object(key) |> ExAws.request(overrides) do
        {:ok, response} ->
          {:ok,
           %{
             byte_size: parse_content_length(extract_header(response, "content-length")),
             content_type: extract_header(response, "content-type") || "application/octet-stream",
             etag: extract_header(response, "etag") |> strip_quotes()
           }}

        {:error, {:http_error, 404, _body}} ->
          {:error, :not_found}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "Deletes `key` from `config.bucket`."
  @spec delete(Config.t(), String.t()) :: :ok | {:error, term()}
  def delete(%Config{} = config, key) do
    with {:ok, overrides} <- Config.ex_aws_overrides(config) do
      case config.bucket |> S3.delete_object(key) |> ExAws.request(overrides) do
        {:ok, _resp} -> :ok
        {:error, {:http_error, 404, _body}} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Generates a short-lived presigned `GET` URL for `key`.

  Options:
    * `:expires_in` - seconds (defaults to `config.signed_url_ttl_seconds`)
    * `:query_params` - extra signed query params (e.g. `response-content-disposition`)
  """
  @spec presigned_get(Config.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def presigned_get(%Config{} = config, key, opts \\ []) do
    with {:ok, ex_aws} <- Config.ex_aws_config(config) do
      presign_opts =
        [
          expires_in: Keyword.get(opts, :expires_in, config.signed_url_ttl_seconds),
          virtual_host: not Config.path_style?(config)
        ]
        |> maybe_put(:query_params, Keyword.get(opts, :query_params))

      S3.presigned_url(ex_aws, :get, config.bucket, key, presign_opts)
    end
  end

  @doc """
  Generates a short-lived presigned `PUT` URL for direct browser uploads.

  Uses `PUT` (not multipart `POST`), which works uniformly across AWS S3,
  Cloudflare R2, Tigris, and MinIO.
  """
  @spec presigned_put(Config.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def presigned_put(%Config{} = config, key, opts \\ []) do
    with {:ok, ex_aws} <- Config.ex_aws_config(config) do
      headers =
        opts
        |> Keyword.get(:headers, [])
        |> maybe_add_content_type(Keyword.get(opts, :content_type))

      presign_opts =
        [
          expires_in: Keyword.get(opts, :expires_in, config.upload_url_ttl_seconds),
          virtual_host: not Config.path_style?(config)
        ]
        |> maybe_put(:headers, if(headers == [], do: nil, else: headers))

      S3.presigned_url(ex_aws, :put, config.bucket, key, presign_opts)
    end
  end

  @doc "Builds an unsigned public URL using `config.public_url` or the configured endpoint."
  @spec public_url(Config.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def public_url(%Config{public_url: base}, key) when is_binary(base) and base != "" do
    sanitized = Url.sanitize(key, :s3) |> String.trim_leading("/")
    {:ok, String.trim_trailing(base, "/") <> "/" <> sanitized}
  end

  def public_url(%Config{} = config, key) do
    with {:ok, ex_aws} <- Config.ex_aws_config(config) do
      sanitized = Url.sanitize(key, :s3) |> String.trim_leading("/")
      scheme = Map.fetch!(ex_aws, :scheme)
      host = Map.fetch!(ex_aws, :host)
      port_part = format_port(scheme, Map.get(ex_aws, :port))

      url =
        if Config.path_style?(config) do
          "#{scheme}#{host}#{port_part}/#{config.bucket}/#{sanitized}"
        else
          "#{scheme}#{config.bucket}.#{host}#{port_part}/#{sanitized}"
        end

      {:ok, url}
    end
  end

  @doc "Verifies bucket access using `HeadBucket`."
  @spec health_check(Config.t()) :: :ok | {:error, term()}
  def health_check(%Config{} = config) do
    with {:ok, overrides} <- Config.ex_aws_overrides(config),
         {:ok, _resp} <- config.bucket |> S3.head_bucket() |> ExAws.request(overrides) do
      :ok
    end
  end

  defp upload_multipart(config, key, path, size, opts) do
    with {:ok, overrides} <- Config.ex_aws_overrides(config),
         s3_opts = build_put_opts(config, opts),
         {:ok, response} <-
           path
           |> Upload.stream_file()
           |> S3.upload(config.bucket, key, s3_opts)
           |> ExAws.request(overrides) do
      {:ok,
       %{
         byte_size: size,
         content_type: Keyword.get(opts, :content_type, "application/octet-stream"),
         etag: extract_header(response, "etag") |> strip_quotes()
       }}
    end
  end

  defp build_put_opts(config, opts) do
    base =
      opts
      |> Keyword.take([
        :cache_control,
        :content_disposition,
        :content_encoding,
        :content_type,
        :expires,
        :storage_class,
        :encryption,
        :meta
      ])
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    acl = Keyword.get(opts, :acl, config.acl)

    if is_atom(acl) and acl not in [nil, :none] do
      Keyword.put(base, :acl, acl)
    else
      base
    end
  end

  defp extract_header(%{headers: headers}, name) when is_list(headers) do
    downcased = String.downcase(name)

    Enum.find_value(headers, fn
      {k, v} when is_binary(k) -> if String.downcase(k) == downcased, do: v
      _other -> nil
    end)
  end

  defp extract_header(_response, _name), do: nil

  defp strip_quotes(nil), do: nil
  defp strip_quotes(value) when is_binary(value), do: String.trim(value, "\"")

  defp parse_content_length(nil), do: 0

  defp parse_content_length(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= 0 -> n
      _other -> 0
    end
  end

  defp maybe_add_content_type(headers, nil), do: headers
  defp maybe_add_content_type(headers, ""), do: headers

  defp maybe_add_content_type(headers, content_type) do
    if Enum.any?(headers, fn {k, _v} -> String.downcase(k) == "content-type" end) do
      headers
    else
      [{"content-type", content_type} | headers]
    end
  end

  defp maybe_put(list, _key, nil), do: list
  defp maybe_put(list, key, value), do: Keyword.put(list, key, value)

  defp format_port("https://", 443), do: ""
  defp format_port("http://", 80), do: ""
  defp format_port(_scheme, nil), do: ""
  defp format_port(_scheme, port) when is_integer(port), do: ":#{port}"
  defp format_port(_scheme, _port), do: ""
end
