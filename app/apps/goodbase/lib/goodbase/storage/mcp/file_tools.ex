defmodule GoodBase.Storage.MCP.FileTools do
  @moduledoc """
  MCP tools to list, inspect, upload, presign, mint download URLs for, and
  soft-delete account files through `GoodBase.Storage`.

  Add this component to a `GoodBase.MCP.Server`, or serve
  `GoodBase.Storage.MCP.Server` directly. Internal storage object keys and
  bucket names are omitted from every tool response.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.Accounts.Scope
  alias GoodBase.MCP.{Context, Result}
  alias GoodBase.Storage
  alias GoodBase.Storage.{Catalog, Config, StoredFile}

  access "list_file_uploaders", scope: :read, permission: "files:view"

  tool "list_file_uploaders",
       "List registered file uploaders, their accepted file types, size limits, visibility, and direct-upload support" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      current_scope = scope()

      uploaders =
        Catalog.uploaders()
        |> Enum.filter(&uploader_visible?(current_scope, &1))
        |> Enum.map(fn mod ->
          %{
            key: mod.key(),
            name: mod.name(),
            visibility: Atom.to_string(mod.visibility()),
            accept: normalize_accept(mod.accept()),
            max_file_size: Storage.max_file_size(mod),
            direct_upload: Storage.direct_upload?(mod)
          }
        end)

      {:ok, Result.ok(%{storage_enabled: Storage.enabled?(), uploaders: uploaders}), state}
    end)
  end

  access "list_files", scope: :read, permission: "files:view"

  tool "list_files",
       "List ready files belonging to this account, newest first. Pass next_after as after for the next page" do
    param(:uploader, :string, description: "Only files for this uploader key, e.g. general")
    param(:filename, :string, description: "Case-insensitive filename substring filter")
    param(:limit, :integer, default: 20, minimum: 1, maximum: 100)
    param(:after, :string, description: "The next_after file id from the previous page")
    annotations(readOnlyHint: true)

    run(fn args, state ->
      limit = args.limit

      opts =
        [
          uploader: blank_to_nil(args[:uploader]),
          filename: blank_to_nil(args[:filename]),
          limit: limit,
          after: blank_to_nil(args[:after])
        ]
        |> Enum.reject(&match?({_, nil}, &1))

      reply(Storage.list_files_page(scope(), opts), state, fn files ->
        next_after = if length(files) == limit, do: List.last(files).id
        %{files: Enum.map(files, &serialize_file/1), next_after: next_after}
      end)
    end)
  end

  access "get_file", scope: :read, permission: "files:view"

  tool "get_file", "Get metadata for one ready file belonging to this account" do
    param(:id, :string, required: true, description: "File id from list_files")
    annotations(readOnlyHint: true)

    run(fn %{id: id}, state ->
      reply(Storage.get_file(scope(), id), state, &serialize_file/1)
    end)
  end

  access "get_file_url", scope: :read, permission: "files:view"

  tool "get_file_url",
       "Mint a short-lived signed download URL (or public URL for public uploaders) for one file" do
    param(:id, :string, required: true, description: "File id from list_files")

    param(:disposition, :string,
      enum: ["inline", "attachment"],
      description: "inline or attachment (active content types always force attachment)"
    )

    param(:version, :string, description: "Variant name (defaults to original)")
    annotations(readOnlyHint: true)

    run(fn args, state ->
      current_scope = scope()

      result =
        with {:ok, file} <- Storage.get_file(current_scope, args.id),
             {:ok, disposition} <- parse_disposition(args[:disposition]),
             {:ok, version} <- parse_version(file, args[:version]),
             {:ok, url} <-
               Storage.url(current_scope, file,
                 version: version,
                 disposition: disposition,
                 absolute: true
               ) do
          effective_disp = Storage.effective_disposition(file.content_type, disposition)

          {:ok,
           %{
             url: url,
             expires_in: url_expires_in(file),
             disposition: Atom.to_string(effective_disp)
           }}
        end

      reply(result, state, & &1)
    end)
  end

  access "upload_file", scope: :write, permission: "files:upload"

  tool "upload_file",
       "Upload a file to this account's storage from base64-encoded bytes. Call list_file_uploaders first to see accepted types and size limits" do
    param(:filename, :string,
      required: true,
      description: "Filename with extension, e.g. report.pdf"
    )

    param(:content_base64, :string, required: true, description: "Base64-encoded file bytes")

    param(:content_type, :string,
      description: "Optional MIME type (inferred from filename if omitted)"
    )

    param(:uploader, :string,
      default: "general",
      description: "Uploader key from list_file_uploaders"
    )

    param(:metadata, :object,
      default: %{},
      description: "Optional caller-defined non-secret metadata"
    )

    run(fn args, state ->
      uploader = blank_to_nil(args[:uploader]) || "general"
      metadata = args[:metadata] || %{}

      result =
        with {:ok, binary} <- decode_base64(args.content_base64) do
          input = %{
            filename: args.filename,
            binary: binary,
            content_type: blank_to_nil(args[:content_type])
          }

          Storage.upload_file(scope(), uploader, input, metadata: metadata)
        end

      reply(result, state, &serialize_file/1)
    end)
  end

  access "presign_file_upload", scope: :write, permission: "files:upload"

  tool "presign_file_upload",
       "Reserve a pending file and mint a short-lived presigned PUT URL for direct cloud upload (S3, R2, or Tigris). After uploading bytes to the returned URL, call confirm_file_upload" do
    param(:filename, :string, required: true, description: "Filename with extension")

    param(:content_type, :string,
      required: true,
      description: "MIME type for the uploaded object"
    )

    param(:byte_size, :integer,
      required: true,
      minimum: 1,
      description: "Exact file size in bytes"
    )

    param(:uploader, :string,
      default: "general",
      description: "Uploader key from list_file_uploaders"
    )

    param(:metadata, :object,
      default: %{},
      description: "Optional caller-defined non-secret metadata"
    )

    run(fn args, state ->
      uploader = blank_to_nil(args[:uploader]) || "general"

      attrs = %{
        filename: args.filename,
        content_type: args.content_type,
        byte_size: args.byte_size,
        metadata: args[:metadata] || %{}
      }

      reply(Storage.prepare_upload(scope(), uploader, attrs), state, fn {file, presign} ->
        %{
          file: serialize_file(file),
          upload: %{
            method: presign.method,
            url: presign.url,
            headers: presign.headers,
            expires_in: presign.expires_in
          }
        }
      end)
    end)
  end

  access "confirm_file_upload", scope: :write, permission: "files:upload"

  tool "confirm_file_upload",
       "Verify a direct-uploaded object in cloud storage and mark the pending file ready" do
    param(:id, :string, required: true, description: "Pending file id from presign_file_upload")

    param(:metadata, :object,
      default: %{},
      description: "Optional metadata to merge into the file"
    )

    run(fn args, state ->
      metadata = args[:metadata] || %{}

      reply(
        Storage.confirm_upload(scope(), args.id, metadata: metadata),
        state,
        &serialize_file/1
      )
    end)
  end

  access "delete_file", scope: :write, permission: "files:delete"

  tool "delete_file",
       "Soft-delete a stored file from this account. Deleting another member's upload requires files:manage" do
    param(:id, :string, required: true, description: "File id to delete")
    annotations(destructiveHint: true)

    run(fn %{id: id}, state ->
      current_scope = scope()

      result =
        with {:ok, file} <- Storage.get_file(current_scope, id) do
          Storage.delete_file(current_scope, file)
        end

      reply(result, state, &%{deleted: &1.id})
    end)
  end

  defp scope, do: Context.current().scope

  defp uploader_visible?(%Scope{} = current_scope, mod) do
    if Scope.superadmin?(current_scope) do
      true
    else
      mod.permission() != :superadmin and mod.read_permission() != :superadmin
    end
  end

  defp normalize_accept(:any), do: "any"
  defp normalize_accept(list) when is_list(list), do: list

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(val) when is_binary(val), do: val

  defp decode_base64(b64) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, binary} -> {:ok, binary}
      :error -> {:error, :invalid_base64}
    end
  end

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
      {:error, :version_not_found}
    end
  rescue
    ArgumentError -> {:error, :version_not_found}
  end

  defp parse_version(_file, _version), do: {:error, {:invalid, :version}}

  defp serialize_file(%StoredFile{} = file) do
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

  defp url_expires_in(%StoredFile{visibility: "public", storage_provider: provider})
       when provider not in ["local", "memory"],
       do: nil

  defp url_expires_in(%StoredFile{}), do: Config.resolve().signed_url_ttl_seconds

  defp reply({:ok, value}, state, fun), do: {:ok, Result.ok(fun.(value)), state}
  defp reply({:ok, file, presign}, state, fun), do: {:ok, Result.ok(fun.({file, presign})), state}
  defp reply({:error, reason}, state, _fun), do: {:ok, Result.error(message(reason)), state}

  defp message(:not_found), do: "Not found in this account."
  defp message(:version_not_found), do: "File variant not found."
  defp message(:unauthorized), do: "Not allowed for this member."
  defp message(:storage_disabled), do: "File uploads are currently disabled."
  defp message(:unknown_uploader), do: "Unknown uploader. Call list_file_uploaders."
  defp message(:not_accepted), do: "File type is not accepted by this uploader."
  defp message(:too_large), do: "File exceeds the maximum allowed size."
  defp message(:empty_file), do: "File cannot be empty."
  defp message(:invalid_filename), do: "Filename is invalid."
  defp message(:invalid_content_type), do: "Content type is invalid."
  defp message(:invalid_size), do: "byte_size must be a positive integer."
  defp message(:invalid_base64), do: "content_base64 must be valid base64."

  defp message(:direct_upload_unsupported),
    do: "Direct presigned uploads are not enabled for this uploader or provider; use upload_file."

  defp message(:upload_not_found), do: "Uploaded object was not found in storage."
  defp message(:missing_bucket), do: "Storage bucket is not configured."
  defp message(:missing_credentials), do: "Storage credentials are not configured."
  defp message(:missing_endpoint), do: "Storage endpoint is not configured."
  defp message({:invalid, field}), do: "#{field} is invalid."

  defp message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, errors} -> "#{field} #{Enum.join(errors, ", ")}" end)
  end

  defp message(_other), do: "Could not process file request."
end
