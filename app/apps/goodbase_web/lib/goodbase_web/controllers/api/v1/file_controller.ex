defmodule GoodBaseWeb.Api.V1.FileController do
  @moduledoc """
  Account-scoped file storage API: list, upload (direct or presigned), inspect,
  mint signed download URLs, and soft-delete managed `StoredFile` records.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Storage
  alias GoodBase.Storage.{Config, StoredFile}

  alias GoodBaseWeb.Schemas.{
    ErrorResponse,
    FileConfirmRequest,
    FileCreateRequest,
    FilePresignRequest,
    FilePresignResponse,
    FileUrlResponse,
    StoredFileListResponse,
    StoredFileResponse,
    ValidationErrorResponse
  }

  alias OpenApiSpex.{MediaType, RequestBody, Schema}

  action_fallback GoodBaseWeb.FallbackController

  tags(["Files"])

  access(:index, scope: :read, permission: "files:view", cross_account: true)
  access(:show, scope: :read, permission: "files:view", cross_account: true)
  access(:url, scope: :read, permission: "files:view", cross_account: true)
  access(:create, scope: :write, permission: "files:upload", cross_account: true)
  access(:presign, scope: :write, permission: "files:upload", cross_account: true)
  access(:confirm, scope: :write, permission: "files:upload", cross_account: true)
  access(:delete, scope: :write, permission: "files:delete", cross_account: true)

  operation(:index,
    summary: "List stored files",
    description: "Ready files belonging to the account, newest first.",
    "x-goodbase": %{
      kind: "query",
      resource: "files",
      cache: %{persist: true, stale_seconds: 30},
      pagination: %{type: "cursor", parameter: "after", next: "next_after"}
    },
    parameters: [
      uploader: [in: :query, type: :string, description: "Filter by uploader key, e.g. `general`"],
      filename: [in: :query, type: :string, description: "Case-insensitive filename substring"],
      limit: [in: :query, type: :integer, description: "1 to 500, default 50"],
      after: [
        in: :query,
        type: :string,
        description: "The `next_after` UUID from the previous page"
      ]
    ],
    responses: [
      ok: {"Stored files", "application/json", StoredFileListResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden: {"Missing scope or `files:view` permission", "application/json", ErrorResponse},
      not_found: {"`after` cursor was not found", "application/json", ErrorResponse},
      unprocessable_entity:
        {"Invalid query parameter", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:show,
    summary: "Get a stored file",
    description: "Returns metadata for one ready file belonging to the account.",
    "x-goodbase": %{kind: "query", resource: "files", cache: %{persist: true}},
    parameters: [
      id: [in: :path, type: :string, description: "Stored file UUID", required: true]
    ],
    responses: [
      ok: {"Stored file", "application/json", StoredFileResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden: {"Missing scope or `files:view` permission", "application/json", ErrorResponse},
      not_found: {"File not found", "application/json", ErrorResponse}
    ]
  )

  operation(:url,
    summary: "Get a file download URL",
    "x-goodbase": %{kind: "action", cache: %{persist: false}},
    description:
      "Mints a short-lived signed URL (or public URL for public uploaders) for the file.",
    parameters: [
      id: [in: :path, type: :string, description: "Stored file UUID", required: true],
      disposition: [
        in: :query,
        type: :string,
        description: "`inline` or `attachment` (active content always forces `attachment`)"
      ],
      version: [
        in: :query,
        type: :string,
        description: "Waffle version name (defaults to `original`)"
      ]
    ],
    responses: [
      ok: {"Signed download URL", "application/json", FileUrlResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden: {"Missing scope or `files:view` permission", "application/json", ErrorResponse},
      not_found: {"File or variant not found", "application/json", ErrorResponse},
      unprocessable_entity:
        {"Invalid query parameter", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:create,
    summary: "Upload a file",
    "x-goodbase": %{kind: "mutation", invalidates: ["files"]},
    description:
      "Uploads a file through the server using either `application/json` (base64) or `multipart/form-data` (`file` field).",
    request_body: %RequestBody{
      description: "File payload",
      required: true,
      content: %{
        "application/json" => %MediaType{schema: FileCreateRequest},
        "multipart/form-data" => %MediaType{
          schema: %Schema{
            type: :object,
            required: [:file],
            properties: %{
              file: %Schema{type: :string, format: :binary},
              uploader: %Schema{type: :string, default: "general"},
              metadata: %Schema{type: :string, description: "Optional JSON object string"}
            }
          }
        }
      }
    },
    responses: [
      created: {"Uploaded file", "application/json", StoredFileResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden:
        {"Missing scope or `files:upload` permission", "application/json", ErrorResponse},
      unprocessable_entity:
        {"Validation or upload error", "application/json", ValidationErrorResponse},
      service_unavailable: {"File uploads are disabled", "application/json", ErrorResponse}
    ]
  )

  operation(:presign,
    summary: "Presign a direct cloud upload",
    "x-goodbase": %{kind: "action", cache: %{persist: false}},
    description:
      "Reserves a pending file and returns a short-lived presigned PUT URL for direct upload to S3, R2, or Tigris.",
    request_body: {"Upload metadata", "application/json", FilePresignRequest},
    responses: [
      created:
        {"Reserved file and presigned PUT target", "application/json", FilePresignResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden:
        {"Missing scope or `files:upload` permission", "application/json", ErrorResponse},
      unprocessable_entity:
        {"Validation error or direct upload unavailable", "application/json",
         ValidationErrorResponse},
      service_unavailable: {"File uploads are disabled", "application/json", ErrorResponse}
    ]
  )

  operation(:confirm,
    summary: "Confirm a direct cloud upload",
    "x-goodbase": %{kind: "mutation", invalidates: ["files"]},
    description: "Verifies the uploaded object with HeadObject and marks the pending file ready.",
    parameters: [
      id: [in: :path, type: :string, description: "Pending stored file UUID", required: true]
    ],
    request_body:
      {"Optional metadata to merge", "application/json", FileConfirmRequest, required: false},
    responses: [
      ok: {"Confirmed file", "application/json", StoredFileResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden:
        {"Missing scope or `files:upload` permission", "application/json", ErrorResponse},
      not_found: {"Pending upload not found", "application/json", ErrorResponse},
      unprocessable_entity: {"Verification failed", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:delete,
    summary: "Delete a stored file",
    "x-goodbase": %{kind: "mutation", invalidates: ["files"]},
    description:
      "Soft-deletes a file. Requires `files:manage` for another member's upload, or `files:delete` for your own.",
    parameters: [
      id: [in: :path, type: :string, description: "Stored file UUID", required: true]
    ],
    responses: [
      no_content: "File soft-deleted",
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden: {"Missing scope or delete permission", "application/json", ErrorResponse},
      not_found: {"File not found", "application/json", ErrorResponse}
    ]
  )

  @doc "Lists ready stored files belonging to the caller's account."
  def index(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, opts} <- parse_list_opts(params),
         {:ok, files} <- Storage.list_files_page(scope, opts) do
      next_after = if length(files) == opts[:limit], do: List.last(files).id
      json(conn, %{data: Enum.map(files, &file_json/1), next_after: next_after})
    else
      error -> handle_storage_error(conn, error)
    end
  end

  @doc "Returns one ready stored file belonging to the caller's account."
  def show(conn, %{"id" => id}) do
    case Storage.get_file(conn.assigns.current_scope, id) do
      {:ok, file} -> json(conn, %{data: file_json(file)})
      error -> handle_storage_error(conn, error)
    end
  end

  @doc "Mints an absolute download or view URL for one stored file."
  def url(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    with {:ok, file} <- Storage.get_file(scope, id),
         {:ok, disposition} <- parse_disposition(params["disposition"]),
         {:ok, version} <- parse_version(file, params["version"]),
         {:ok, raw_url} <-
           Storage.url(scope, file,
             version: version,
             disposition: disposition,
             absolute: true
           ) do
      effective_disp = Storage.effective_disposition(file.content_type, disposition)
      expires_in = url_expires_in(file)

      json(conn, %{
        data: %{
          url: absolute_url(raw_url),
          expires_in: expires_in,
          disposition: Atom.to_string(effective_disp)
        }
      })
    else
      error -> handle_storage_error(conn, error)
    end
  end

  @doc "Uploads a file via multipart form-data or JSON base64."
  def create(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, uploader, upload_input, metadata} <- extract_create_payload(params),
         {:ok, file} <- Storage.upload_file(scope, uploader, upload_input, metadata: metadata) do
      conn
      |> put_status(:created)
      |> json(%{data: file_json(file)})
    else
      error -> handle_storage_error(conn, error)
    end
  end

  @doc "Reserves a pending file and returns a presigned PUT target for direct upload."
  def presign(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, uploader, attrs} <- extract_presign_payload(params),
         {:ok, file, presign} <- Storage.prepare_upload(scope, uploader, attrs) do
      conn
      |> put_status(:created)
      |> json(%{
        data: %{
          file: file_json(file),
          upload: %{
            method: presign.method,
            url: presign.url,
            headers: presign.headers,
            expires_in: presign.expires_in
          }
        }
      })
    else
      error -> handle_storage_error(conn, error)
    end
  end

  @doc "Verifies a direct-uploaded object via HeadObject and marks the file ready."
  def confirm(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    with {:ok, metadata} <- parse_optional_metadata(params["metadata"]),
         {:ok, file} <- Storage.confirm_upload(scope, id, metadata: metadata) do
      json(conn, %{data: file_json(file)})
    else
      error -> handle_storage_error(conn, error)
    end
  end

  @doc "Soft-deletes a stored file belonging to the caller's account."
  def delete(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, file} <- Storage.get_file(scope, id),
         {:ok, _deleted} <- Storage.delete_file(scope, file) do
      send_resp(conn, :no_content, "")
    else
      error -> handle_storage_error(conn, error)
    end
  end

  ## Parameter parsing

  defp parse_list_opts(params) do
    with {:ok, limit} <- parse_integer(params["limit"], :limit),
         {:ok, uploader} <- parse_optional_string(params["uploader"], :uploader),
         {:ok, filename} <- parse_optional_string(params["filename"], :filename),
         {:ok, after_id} <- parse_optional_string(params["after"], :after) do
      opts =
        [uploader: uploader, filename: filename, limit: limit || 50, after: after_id]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)

      {:ok, opts}
    end
  end

  defp parse_integer(nil, _field), do: {:ok, nil}
  defp parse_integer(value, _field) when is_integer(value), do: {:ok, value}

  defp parse_integer(value, field) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> {:ok, n}
      _ -> {:error, {:invalid, field}}
    end
  end

  defp parse_integer(_value, field), do: {:error, {:invalid, field}}

  defp parse_optional_string(nil, _field), do: {:ok, nil}
  defp parse_optional_string("", _field), do: {:ok, nil}
  defp parse_optional_string(value, _field) when is_binary(value), do: {:ok, value}
  defp parse_optional_string(_value, field), do: {:error, {:invalid, field}}

  defp parse_disposition(nil), do: {:ok, nil}
  defp parse_disposition(""), do: {:ok, nil}
  defp parse_disposition("inline"), do: {:ok, :inline}
  defp parse_disposition("attachment"), do: {:ok, :attachment}
  defp parse_disposition(_other), do: {:error, {:invalid, :disposition}}

  defp parse_version(_file, nil), do: {:ok, :original}
  defp parse_version(_file, ""), do: {:ok, :original}
  defp parse_version(_file, "original"), do: {:ok, :original}

  defp parse_version(%StoredFile{variants: variants}, version)
       when is_map(variants) and is_binary(version) do
    if Map.has_key?(variants, version) do
      {:ok, String.to_existing_atom(version)}
    else
      {:error, :not_found}
    end
  rescue
    ArgumentError -> {:error, :not_found}
  end

  defp parse_version(_file, _version), do: {:error, {:invalid, :version}}

  defp extract_create_payload(%{"file" => %Plug.Upload{} = upload} = params) do
    with {:ok, uploader} <- extract_uploader(params),
         {:ok, metadata} <- parse_optional_metadata(params["metadata"]) do
      {:ok, uploader, upload, metadata}
    end
  end

  defp extract_create_payload(%{"filename" => filename, "content_base64" => b64} = params)
       when is_binary(filename) and is_binary(b64) do
    with {:ok, uploader} <- extract_uploader(params),
         {:ok, binary} <- decode_base64(b64),
         {:ok, metadata} <- parse_optional_metadata(params["metadata"]) do
      input = %{
        filename: filename,
        binary: binary,
        content_type: params["content_type"]
      }

      {:ok, uploader, input, metadata}
    end
  end

  defp extract_create_payload(_params), do: {:error, {:invalid, :file}}

  defp extract_presign_payload(params) do
    with {:ok, uploader} <- extract_uploader(params),
         {:ok, filename} <- require_string(params["filename"], :filename),
         {:ok, content_type} <- require_string(params["content_type"], :content_type),
         {:ok, byte_size} <- require_positive_int(params["byte_size"], :byte_size),
         {:ok, metadata} <- parse_optional_metadata(params["metadata"]) do
      attrs = %{
        filename: filename,
        content_type: content_type,
        byte_size: byte_size,
        metadata: metadata
      }

      {:ok, uploader, attrs}
    end
  end

  defp extract_uploader(params) do
    case Map.get(params, "uploader", "general") do
      nil -> {:ok, "general"}
      "" -> {:ok, "general"}
      val when is_binary(val) -> {:ok, val}
      _other -> {:error, {:invalid, :uploader}}
    end
  end

  defp require_string(val, _field) when is_binary(val) and val != "", do: {:ok, val}
  defp require_string(_val, field), do: {:error, {:invalid, field}}

  defp require_positive_int(val, _field) when is_integer(val) and val > 0, do: {:ok, val}
  defp require_positive_int(_val, field), do: {:error, {:invalid, field}}

  defp decode_base64(b64) do
    case Base.decode64(b64) do
      {:ok, binary} -> {:ok, binary}
      :error -> {:error, {:invalid, :content_base64}}
    end
  end

  defp parse_optional_metadata(nil), do: {:ok, %{}}
  defp parse_optional_metadata(""), do: {:ok, %{}}
  defp parse_optional_metadata(map) when is_map(map), do: {:ok, map}

  defp parse_optional_metadata(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _other -> {:error, {:invalid, :metadata}}
    end
  end

  defp parse_optional_metadata(_other), do: {:error, {:invalid, :metadata}}

  ## Serialization & error translation

  defp file_json(%StoredFile{} = file) do
    %{
      id: file.id,
      uploader: file.uploader,
      status: file.status,
      storage_provider: file.storage_provider,
      filename: file.filename,
      content_type: file.content_type,
      byte_size: file.byte_size,
      visibility: file.visibility,
      etag: file.etag,
      checksum_sha256: file.checksum_sha256,
      variants: public_variants(file.variants),
      metadata: file.metadata || %{},
      uploaded_by_id: file.uploaded_by_id,
      uploaded_by_service_account_id: file.uploaded_by_service_account_id,
      confirmed_at: file.confirmed_at,
      inserted_at: file.inserted_at
    }
  end

  defp public_variants(variants) when is_map(variants) do
    Map.new(variants, fn {name, info} ->
      meta = if is_map(info), do: Map.take(info, ["content_type", "byte_size"]), else: %{}
      {name, meta}
    end)
  end

  defp public_variants(_other), do: %{}

  defp absolute_url("/" <> _rest = path), do: GoodBaseWeb.Endpoint.url() <> path
  defp absolute_url(url), do: url

  defp url_expires_in(%StoredFile{visibility: "public", storage_provider: provider})
       when provider not in ["local", "memory"],
       do: nil

  defp url_expires_in(%StoredFile{}), do: Config.resolve().signed_url_ttl_seconds

  defp handle_storage_error(conn, {:error, :storage_disabled}) do
    conn
    |> put_status(:service_unavailable)
    |> json(%{errors: %{detail: "File uploads are currently disabled"}})
  end

  defp handle_storage_error(_conn, {:error, :unauthorized}), do: {:error, :forbidden}
  defp handle_storage_error(_conn, {:error, :not_found}), do: {:error, :not_found}
  defp handle_storage_error(_conn, {:error, {:invalid, _}} = err), do: err
  defp handle_storage_error(_conn, {:error, %Ecto.Changeset{}} = err), do: err

  defp handle_storage_error(conn, {:error, reason}) do
    {field, message} = storage_validation_error(reason)

    conn
    |> put_status(:unprocessable_entity)
    |> json(%{errors: %{field => [message]}})
  end

  defp storage_validation_error(:unknown_uploader), do: {:uploader, "is unknown"}
  defp storage_validation_error(:not_accepted), do: {:file, "file type is not accepted"}
  defp storage_validation_error(:too_large), do: {:file, "exceeds the maximum allowed size"}
  defp storage_validation_error(:empty_file), do: {:file, "cannot be empty"}
  defp storage_validation_error(:invalid_filename), do: {:filename, "is invalid"}
  defp storage_validation_error(:invalid_content_type), do: {:content_type, "is invalid"}
  defp storage_validation_error(:invalid_size), do: {:byte_size, "must be a positive integer"}

  defp storage_validation_error(:direct_upload_unsupported),
    do: {:storage, "direct uploads are not enabled for this uploader or provider"}

  defp storage_validation_error(:upload_not_found),
    do: {:file, "uploaded object was not found in storage"}

  defp storage_validation_error(:missing_bucket),
    do: {:storage, "storage bucket is not configured"}

  defp storage_validation_error(:missing_credentials),
    do: {:storage, "storage credentials are not configured"}

  defp storage_validation_error(:missing_endpoint),
    do: {:storage, "storage endpoint is not configured"}

  defp storage_validation_error(_other), do: {:file, "could not process file request"}
end
