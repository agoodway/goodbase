defmodule GoodBase.Storage do
  @moduledoc """
  Managed cloud and local file storage built on Waffle, `ExAws.S3`, and `Req`.

  Supports AWS S3, Cloudflare R2, Tigris, custom S3-compatible endpoints, local
  disk (development default), and an isolated in-memory store (test default).
  Every uploaded file is tracked in `stored_files` with its recorded provider,
  bucket, immutable storage key, and lifecycle status (`pending` -> `ready` ->
  `deleted`).
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Account, Scope, ServiceAccount, User}
  alias GoodBase.{Audit, Authorization, Repo, Settings}
  alias GoodBase.ServiceAccounts.Credentials
  alias GoodBase.Storage.{Adapter, Catalog, Config, Lifecycle, PurgeDeleted, StoredFile}
  alias GoodBase.Storage.Backends.{Local, Memory}

  @inline_safe_content_types MapSet.new([
                               "image/png",
                               "image/jpeg",
                               "image/gif",
                               "image/webp",
                               "image/avif",
                               "application/pdf",
                               "text/plain"
                             ])

  ## Runtime settings helpers

  @doc "Returns whether new file uploads are currently enabled."
  @spec enabled?() :: boolean()
  def enabled?, do: Settings.get("storage:enabled")

  @doc "Returns the current resolved `GoodBase.Storage.Config`."
  @spec config(keyword()) :: Config.t()
  def config(overrides \\ []), do: Config.resolve(overrides)

  @doc "Returns the default signed download URL TTL in seconds."
  @spec signed_url_ttl_seconds() :: pos_integer()
  def signed_url_ttl_seconds, do: Settings.get("storage:signed_url_ttl_seconds")

  @doc """
  Returns the effective per-file byte limit for `uploader_key_or_mod`, falling
  back to `storage:max_file_size_mb`.
  """
  @spec max_file_size(String.t() | module()) :: pos_integer()
  def max_file_size(uploader_key_or_mod) do
    uploader = Catalog.fetch!(uploader_key_or_mod)
    uploader.max_file_size() || Config.max_file_size_bytes(Config.resolve())
  end

  @doc """
  Returns `true` when `uploader_key_or_mod` should upload directly from the
  browser via presigned `PUT` (direct uploads enabled, cloud provider active,
  and the uploader has no synchronous derivative transforms).
  """
  @spec direct_upload?(String.t() | module()) :: boolean()
  def direct_upload?(uploader_key_or_mod) do
    uploader = Catalog.fetch!(uploader_key_or_mod)
    cfg = Config.resolve()
    cfg.direct_uploads and Config.remote?(cfg) and uploader.versions() == [:original]
  end

  @doc "Checks connectivity to the active storage backend without exposing secrets."
  @spec health_check() :: :ok | {:error, term()}
  def health_check, do: Adapter.health_check(Config.resolve())

  @doc """
  Reads the raw bytes of a `local` or `memory` `StoredFile` for serving through
  a signed download controller.
  """
  @spec read_local_object(StoredFile.t(), atom()) :: {:ok, binary()} | {:error, term()}
  def read_local_object(file, version \\ :original)

  def read_local_object(
        %StoredFile{status: "ready", storage_provider: provider} = file,
        version
      )
      when provider in ["local", "memory"] do
    key = resolve_version_key(file, version)
    cfg = Config.resolve(provider: provider, bucket: file.bucket || "")

    cond do
      is_nil(key) ->
        {:error, :not_found}

      provider == "memory" ->
        case Memory.get(cfg, key) do
          {:ok, binary, _meta} -> {:ok, binary}
          {:error, reason} -> {:error, reason}
        end

      provider == "local" ->
        with {:ok, path} <- Local.resolve_existing_path(cfg, key) do
          File.read(path)
        end
    end
  end

  def read_local_object(_file, _version), do: {:error, :not_found}

  ## Direct-to-cloud presigned PUT flow

  @doc """
  Reserves a `pending` `StoredFile` and mints a short-lived presigned `PUT` URL
  for direct browser-to-cloud upload.

  `attrs` expects `"filename"` / `:filename`, optional `"content_type"` /
  `:content_type`, `"byte_size"` / `:byte_size`, and `"metadata"` / `:metadata`.
  """
  @spec prepare_upload(Scope.t() | nil, String.t() | module(), map()) ::
          {:ok, StoredFile.t(), map()} | {:error, term()}
  def prepare_upload(scope, uploader_key_or_mod, attrs) when is_map(attrs) do
    with :ok <- ensure_enabled(),
         {:ok, uploader} <- fetch_uploader(uploader_key_or_mod),
         cfg = Config.resolve(bucket: uploader.bucket()),
         true <- Config.remote?(cfg) || {:error, :direct_upload_unsupported},
         {:ok, filename} <- sanitize_filename(attr(attrs, :filename)),
         content_type = resolve_content_type(attr(attrs, :content_type), filename),
         :ok <- validate_accept(uploader, filename, content_type),
         byte_size = parse_byte_size(attr(attrs, :byte_size)),
         :ok <- validate_size(uploader, cfg, byte_size),
         :ok <-
           Lifecycle.check_upload(scope, account_id(scope), uploader, %{
             filename: filename,
             byte_size: byte_size,
             content_type: content_type
           }),
         file_id = Ecto.UUID.generate(),
         storage_key = build_storage_key(cfg, scope, uploader.key(), file_id, filename),
         {:ok, put_url} <-
           Adapter.presigned_put(
             cfg,
             storage_key,
             [content_type: content_type, expires_in: cfg.upload_url_ttl_seconds],
             %{uploader: uploader.key(), account_id: account_id(scope)}
           ) do
      metadata = normalize_metadata(attr(attrs, :metadata))

      insert_fn = fn ->
        %StoredFile{
          id: file_id,
          account_id: account_id(scope),
          uploaded_by_id: user_id(scope),
          uploaded_by_service_account_id: service_account_id(scope, account_id(scope))
        }
        |> StoredFile.create_changeset(%{
          uploader: uploader.key(),
          status: "pending",
          storage_provider: cfg.provider,
          bucket: blank_to_nil(cfg.bucket),
          storage_key: storage_key,
          filename: filename,
          content_type: content_type,
          byte_size: byte_size,
          visibility: Atom.to_string(uploader.visibility()),
          metadata: metadata
        })
        |> Repo.insert()
      end

      with {:ok, file} <- run_upload_transaction(scope, uploader, insert_fn) do
        presign = %{
          url: put_url,
          method: "PUT",
          headers: %{"content-type" => content_type},
          expires_in: cfg.upload_url_ttl_seconds
        }

        {:ok, file, presign}
      end
    end
  end

  @doc """
  Confirms a `pending` direct upload after the browser finishes its `PUT`.

  Verifies object existence and actual `Content-Length` via `HeadObject`. If
  the uploaded object exceeds the uploader's size cap, deletes it immediately
  and returns `{:error, :too_large}`.
  """
  @spec confirm_upload(Scope.t() | nil, Ecto.UUID.t(), keyword()) ::
          {:ok, StoredFile.t()} | {:error, term()}
  def confirm_upload(scope, file_id, opts \\ []) do
    with {:ok, %StoredFile{} = file} <- fetch_pending_for_confirm(scope, file_id),
         {:ok, uploader} <- fetch_uploader(file.uploader),
         file_cfg = Config.resolve(provider: file.storage_provider, bucket: file.bucket || ""),
         {:ok, head} <-
           Adapter.head(file_cfg, file.storage_key, %{
             uploader: file.uploader,
             account_id: file.account_id
           }),
         :ok <- verify_uploaded_size(uploader, file_cfg, file, head.byte_size) do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      extra_metadata = opts |> Keyword.get(:metadata, %{}) |> normalize_metadata()
      merged_metadata = Map.merge(file.metadata || %{}, extra_metadata)

      attrs = %{
        byte_size: head.byte_size,
        content_type: head.content_type || file.content_type,
        etag: head.etag,
        metadata: merged_metadata,
        confirmed_at: now
      }

      run_upload_transaction(scope, uploader, fn -> do_confirm_upload(scope, file, attrs) end)
    end
  end

  defp do_confirm_upload(scope, file, attrs) do
    with {:ok, updated} <- file |> StoredFile.confirm_changeset(attrs) |> Repo.update(),
         :ok <- Lifecycle.after_write(:after_confirm, scope, updated) do
      Audit.log(scope, "file.uploaded", {"stored_file", updated.id},
        metadata: audit_metadata(updated, "direct")
      )

      {:ok, updated}
    end
  end

  @doc """
  Cancels a `pending` upload reserved by `scope` and deletes its object if any.
  """
  @spec cancel_pending_upload(Scope.t() | nil, Ecto.UUID.t()) :: :ok | {:error, term()}
  def cancel_pending_upload(scope, file_id) do
    case fetch_pending_for_confirm(scope, file_id) do
      {:ok, %StoredFile{} = file} ->
        PurgeDeleted.purge_one(file)

      {:error, :not_found} ->
        :ok
    end
  end

  ## Server-side Waffle upload flow

  @doc """
  Stores an uploaded file through the uploader's Waffle definition (`Uploader.store/1`),
  running any synchronous transforms, and inserts a `ready` `StoredFile` row.

  Accepts `%Waffle.File{}`, `%Plug.Upload{}`, or a map with `:path` and
  `:filename` (and optional `:content_type`).
  """
  @spec upload_file(Scope.t() | nil, String.t() | module(), term(), keyword()) ::
          {:ok, StoredFile.t()} | {:error, term()}
  def upload_file(scope, uploader_key_or_mod, upload, opts \\ []) do
    do_upload_file(scope, uploader_key_or_mod, upload, opts)
  after
    cleanup_tempfile_upload(upload)
  end

  @doc """
  Stores an uploaded file through `uploader_key_or_mod` for a caller that was
  already authorized by its owning domain context without an account scope
  (for example, an anonymous support chat visitor or a signed-in user on a
  public page).

  Enforces storage enablement, accepted types, filename sanitization, and size
  limits identically to `upload_file/4`.

  Options:
    * `:scope` - optional `%Scope{}` to populate the uploader and record an
      audit log entry when a signed-in user or service account is present
    * `:account_id` - optional account UUID (defaults to `scope.account.id` or `nil`)
    * `:uploaded_by_id` - optional user UUID (defaults to `scope.user.id` or `nil`)
    * `:metadata` - optional map of string/atom keys stored on the file row
  """
  @spec upload_unscoped_file(String.t() | module(), term(), keyword()) ::
          {:ok, StoredFile.t()} | {:error, term()}
  def upload_unscoped_file(uploader_key_or_mod, upload, opts \\ []) do
    do_upload_unscoped_file(uploader_key_or_mod, upload, opts)
  after
    cleanup_tempfile_upload(upload)
  end

  defp cleanup_tempfile_upload(%Waffle.File{is_tempfile?: true, path: path})
       when is_binary(path) do
    _ = File.rm(path)
    :ok
  end

  defp cleanup_tempfile_upload(_upload), do: :ok

  defp do_upload_unscoped_file(uploader_key_or_mod, upload, opts) do
    scope = Keyword.get(opts, :scope)
    acc_id = Keyword.get(opts, :account_id, account_id(scope))
    uid = Keyword.get(opts, :uploaded_by_id, user_id(scope))

    with :ok <- ensure_enabled(),
         {:ok, uploader} <- fetch_uploader(uploader_key_or_mod),
         {:ok, waffle_file, filename, content_type, byte_size, sha256} <-
           prepare_waffle_input(upload),
         cfg = Config.resolve(bucket: uploader.bucket()),
         :ok <- validate_accept(uploader, filename, content_type),
         :ok <- validate_size(uploader, cfg, byte_size),
         :ok <-
           Lifecycle.check_upload(scope, acc_id, uploader, %{
             filename: filename,
             byte_size: byte_size,
             content_type: content_type
           }) do
      file_id = Ecto.UUID.generate()
      storage_key = build_storage_key_for_account(cfg, acc_id, uploader.key(), file_id, filename)
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      metadata = opts |> Keyword.get(:metadata, %{}) |> normalize_metadata()

      draft = %StoredFile{
        id: file_id,
        account_id: acc_id,
        uploaded_by_id: uid,
        uploaded_by_service_account_id: if(is_nil(uid), do: service_account_id(scope, acc_id)),
        uploader: uploader.key(),
        status: "ready",
        storage_provider: cfg.provider,
        bucket: blank_to_nil(cfg.bucket),
        storage_key: storage_key,
        filename: filename,
        content_type: content_type,
        byte_size: byte_size,
        checksum_sha256: sha256,
        visibility: Atom.to_string(uploader.visibility()),
        metadata: metadata,
        confirmed_at: now
      }

      store_and_insert_uploaded_file(scope, uploader, waffle_file, draft, cfg)
    end
  end

  defp store_and_insert_uploaded_file(scope, uploader, waffle_file, draft, cfg) do
    with {:ok, _stored_name} <- uploader.store({waffle_file, draft}) do
      variants = collect_variants(uploader, waffle_file, draft, cfg)
      persist_uploaded_file_or_cleanup(scope, draft, variants, cfg)
    end
  end

  defp persist_uploaded_file_or_cleanup(scope, draft, variants, cfg) do
    case Repo.transact(fn -> do_insert_uploaded_file(scope, draft, variants) end) do
      {:ok, file} ->
        {:ok, file}

      {:error, reason} ->
        _ = cleanup_draft_objects(cfg, draft, variants)
        {:error, reason}
    end
  end

  defp do_upload_file(scope, uploader_key_or_mod, upload, opts) do
    with :ok <- ensure_enabled(),
         {:ok, uploader} <- fetch_uploader(uploader_key_or_mod),
         :ok <- precheck_upload_auth(scope, uploader),
         {:ok, waffle_file, filename, content_type, byte_size, sha256} <-
           prepare_waffle_input(upload),
         cfg = Config.resolve(bucket: uploader.bucket()),
         :ok <- validate_accept(uploader, filename, content_type),
         :ok <- validate_size(uploader, cfg, byte_size),
         :ok <-
           Lifecycle.check_upload(scope, account_id(scope), uploader, %{
             filename: filename,
             byte_size: byte_size,
             content_type: content_type
           }) do
      file_id = Ecto.UUID.generate()
      storage_key = build_storage_key(cfg, scope, uploader.key(), file_id, filename)
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      metadata = opts |> Keyword.get(:metadata, %{}) |> normalize_metadata()

      draft = %StoredFile{
        id: file_id,
        account_id: account_id(scope),
        uploaded_by_id: user_id(scope),
        uploaded_by_service_account_id: service_account_id(scope, account_id(scope)),
        uploader: uploader.key(),
        status: "ready",
        storage_provider: cfg.provider,
        bucket: blank_to_nil(cfg.bucket),
        storage_key: storage_key,
        filename: filename,
        content_type: content_type,
        byte_size: byte_size,
        checksum_sha256: sha256,
        visibility: Atom.to_string(uploader.visibility()),
        metadata: metadata,
        confirmed_at: now
      }

      case uploader.store({waffle_file, draft}) do
        {:ok, _stored_name} ->
          variants = collect_variants(uploader, waffle_file, draft, cfg)
          persist_uploaded_file(scope, uploader, cfg, draft, variants)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp persist_uploaded_file(scope, uploader, cfg, draft, variants) do
    insert_fn = fn -> do_insert_uploaded_file(scope, draft, variants) end

    case run_upload_transaction(scope, uploader, insert_fn) do
      {:ok, file} ->
        {:ok, file}

      {:error, reason} ->
        _ = cleanup_draft_objects(cfg, draft, variants)
        {:error, reason}
    end
  end

  defp do_insert_uploaded_file(scope, draft, variants) do
    attrs = %{
      uploader: draft.uploader,
      status: "ready",
      storage_provider: draft.storage_provider,
      bucket: draft.bucket,
      storage_key: draft.storage_key,
      filename: draft.filename,
      content_type: draft.content_type,
      byte_size: draft.byte_size,
      checksum_sha256: draft.checksum_sha256,
      visibility: draft.visibility,
      variants: variants,
      metadata: draft.metadata,
      confirmed_at: draft.confirmed_at
    }

    with {:ok, file} <-
           %StoredFile{
             id: draft.id,
             account_id: draft.account_id,
             uploaded_by_id: draft.uploaded_by_id,
             uploaded_by_service_account_id: draft.uploaded_by_service_account_id
           }
           |> StoredFile.create_changeset(attrs)
           |> Repo.insert(),
         :ok <- Lifecycle.after_write(:after_confirm, scope, file) do
      maybe_audit_upload(scope, file, "server")
      {:ok, file}
    end
  end

  defp maybe_audit_upload(scope, file, mode) do
    if user_id(scope) || service_account_id(scope, account_id(scope)) do
      Audit.log(scope, "file.uploaded", {"stored_file", file.id},
        metadata: audit_metadata(file, mode)
      )
    else
      :ok
    end
  end

  ## Reads, URLs, and Deletes (Account-scoped)

  @doc "Fetches a ready `StoredFile` belonging to `scope`'s account (or any file for a superadmin)."
  @spec get_file(Scope.t() | nil, Ecto.UUID.t()) :: {:ok, StoredFile.t()} | {:error, term()}
  def get_file(%Scope{account: %Account{id: account_id}} = scope, file_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(file_id || ""),
         %StoredFile{} = file <-
           Repo.one(
             from f in StoredFile,
               where: f.id == ^uuid and f.account_id == ^account_id and f.status == "ready"
           ),
         :ok <- check_read_auth(scope, file) do
      {:ok, file}
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :not_found}
    end
  end

  def get_file(%Scope{account: nil} = scope, file_id) do
    if Scope.superadmin?(scope) and not Scope.admin_api_key?(scope) do
      get_file_admin(file_id)
    else
      {:error, :unauthorized}
    end
  end

  def get_file(_scope, _file_id), do: {:error, :unauthorized}

  @doc """
  Lists `ready` files for `scope`'s account.

  Options: `:uploader`, `:limit` (default 50).
  """
  @spec list_files(Scope.t() | nil, keyword()) :: [StoredFile.t()]
  def list_files(scope, opts \\ [])

  def list_files(%Scope{account: %Account{id: account_id}}, opts) do
    limit = Keyword.get(opts, :limit, 50)
    uploader = Keyword.get(opts, :uploader)

    from(f in StoredFile,
      where: f.account_id == ^account_id and f.status == "ready",
      order_by: [desc: f.inserted_at],
      limit: ^limit
    )
    |> maybe_filter_uploader(uploader)
    |> Repo.all()
  end

  def list_files(_scope, _opts), do: []

  @doc """
  Lists a cursor-paginated page of `ready` files for `scope`'s account.

  Options:
    * `:uploader` - filter by registered uploader key
    * `:filename` - case-insensitive substring match
    * `:limit` - 1 to 500 (default 50)
    * `:after` - UUID of the last file from the previous page
  """
  @spec list_files_page(Scope.t() | nil, keyword()) :: {:ok, [StoredFile.t()]} | {:error, term()}
  def list_files_page(scope, opts \\ [])

  def list_files_page(%Scope{account: %Account{id: account_id}} = scope, opts) do
    with :ok <- check_permission(scope, "files:view"),
         {:ok, validated} <- validate_list_page_opts(opts),
         base_query =
           from(f in StoredFile, where: f.account_id == ^account_id and f.status == "ready"),
         {:ok, query} <- apply_after_cursor(base_query, validated[:after]) do
      files =
        query
        |> maybe_filter_uploader(validated[:uploader])
        |> maybe_filter_filename(validated[:filename])
        |> order_by([f], desc: f.inserted_at, desc: f.id)
        |> limit(^validated[:limit])
        |> Repo.all()

      {:ok, files}
    end
  end

  def list_files_page(_scope, _opts), do: {:error, :unauthorized}

  @doc """
  Returns the effective disposition (`:inline` or `:attachment`) for `content_type`
  given the requested disposition (`:inline`, `:attachment`, or `nil`).
  """
  @spec effective_disposition(String.t() | nil, :inline | :attachment | nil) ::
          :inline | :attachment
  def effective_disposition(content_type, requested \\ nil) do
    case requested do
      :attachment ->
        :attachment

      _ ->
        if MapSet.member?(@inline_safe_content_types, content_type),
          do: :inline,
          else: :attachment
    end
  end

  @doc """
  Returns a download or view URL for `file` after verifying `scope` may read it.

  Options:
    * `:version` - Waffle version atom (default `:original`)
    * `:disposition` - `:inline` or `:attachment` (defaults to safe disposition
      per content type; `.svg`, `.html`, etc. always force `:attachment`)
    * `:expires_in` - override signed URL TTL in seconds
    * `:absolute` - when `true`, local/memory URLs include the endpoint origin
      (default `false`)
  """
  @spec url(Scope.t() | nil, StoredFile.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def url(scope, file, opts \\ [])

  def url(scope, %StoredFile{status: "ready"} = file, opts) do
    with :ok <- check_read_auth(scope, file) do
      build_url_for_file(file, opts)
    end
  end

  def url(_scope, %StoredFile{}, _opts), do: {:error, :not_found}

  @doc """
  Returns a short-lived signed download or view URL for a `ready` file whose
  caller has already been authorized by the owning domain context (such as a
  public support chat message owned by an anonymous visitor or cross-account
  customer).

  Accepts the same options as `url/3` and always forces `:signed` URLs.
  """
  @spec signed_url(StoredFile.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def signed_url(file, opts \\ [])

  def signed_url(%StoredFile{status: "ready"} = file, opts) do
    build_url_for_file(file, Keyword.put_new(opts, :signed, true))
  end

  def signed_url(%StoredFile{}, _opts), do: {:error, :not_found}

  @doc """
  Soft-deletes `file` inside a permission-checked transaction (`files:manage`
  for any account file, or `files:delete` for a file uploaded by the same user
  or service account).
  """
  @spec delete_file(Scope.t() | nil, StoredFile.t()) :: {:ok, StoredFile.t()} | {:error, term()}
  def delete_file(
        %Scope{account: %Account{id: account_id}} = scope,
        %StoredFile{account_id: account_id} = file
      ) do
    required_permission = if uploaded_by?(scope, file), do: "files:delete", else: "files:manage"

    Authorization.permission_transaction(scope, required_permission, fn _resolved ->
      soft_delete(scope, file)
    end)
  end

  def delete_file(%Scope{account: nil} = scope, %StoredFile{} = file) do
    if Scope.superadmin?(scope) and not Scope.admin_api_key?(scope) do
      admin_delete_file(scope, file)
    else
      {:error, :unauthorized}
    end
  end

  def delete_file(_scope, _file), do: {:error, :unauthorized}

  ## Superadmin operator functions (used by /admin/files)

  @doc """
  Lists files across the entire installation for `/admin/files`.

  Options:
    * `:filename` - case-insensitive substring match
    * `:status` - `"ready"`, `"pending"`, or `"deleted"`
    * `:uploader` - uploader key
    * `:provider` - storage provider
    * `:limit` - max rows (default 100)
  """
  @spec list_all_files(keyword()) :: [StoredFile.t()]
  def list_all_files(opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)

    from(f in StoredFile,
      preload: [:account, :uploaded_by],
      order_by: [desc: f.inserted_at],
      limit: ^limit
    )
    |> maybe_filter_filename(Keyword.get(opts, :filename))
    |> maybe_filter_status(Keyword.get(opts, :status))
    |> maybe_filter_uploader(Keyword.get(opts, :uploader))
    |> maybe_filter_provider(Keyword.get(opts, :provider))
    |> Repo.all()
  end

  @doc "Fetches any file by ID (any status) for superadmins, preloading the account and the uploader."
  @spec get_file_admin(Ecto.UUID.t()) :: {:ok, StoredFile.t()} | {:error, :not_found}
  def get_file_admin(file_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(file_id || ""),
         %StoredFile{} = file <-
           Repo.one(
             from f in StoredFile,
               where: f.id == ^uuid,
               preload: [:account, :uploaded_by, :uploaded_by_service_account]
           ) do
      {:ok, file}
    else
      _other -> {:error, :not_found}
    end
  end

  @doc "Returns aggregate counts and total bytes across `stored_files` for `/admin/files`."
  @spec admin_stats() :: %{
          ready_count: non_neg_integer(),
          ready_bytes: non_neg_integer(),
          pending_count: non_neg_integer(),
          deleted_count: non_neg_integer()
        }
  def admin_stats do
    rows =
      from(f in StoredFile,
        group_by: f.status,
        select: {f.status, count(f.id), coalesce(sum(f.byte_size), 0)}
      )
      |> Repo.all()
      |> Map.new(fn {status, count, bytes} -> {status, {count, decimal_to_integer(bytes)}} end)

    {ready_count, ready_bytes} = Map.get(rows, "ready", {0, 0})
    {pending_count, _} = Map.get(rows, "pending", {0, 0})
    {deleted_count, _} = Map.get(rows, "deleted", {0, 0})

    %{
      ready_count: ready_count,
      ready_bytes: ready_bytes,
      pending_count: pending_count,
      deleted_count: deleted_count
    }
  end

  @doc "Builds a signed download URL for a superadmin."
  @spec admin_url(Scope.t() | nil, StoredFile.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def admin_url(scope, file, opts \\ [])

  def admin_url(scope, %StoredFile{status: "ready"} = file, opts) do
    if Scope.superadmin?(scope) do
      build_url_for_file(file, opts)
    else
      {:error, :unauthorized}
    end
  end

  def admin_url(_scope, _file, _opts), do: {:error, :not_found}

  @doc "Soft-deletes any file as a superadmin."
  @spec admin_delete_file(Scope.t() | nil, StoredFile.t()) ::
          {:ok, StoredFile.t()} | {:error, term()}
  def admin_delete_file(scope, %StoredFile{} = file) do
    if Scope.superadmin?(scope) do
      Repo.transact(fn -> soft_delete(scope, file) end)
    else
      {:error, :unauthorized}
    end
  end

  @doc "Immediately purges a deleted or pending file and its cloud objects as a superadmin."
  @spec admin_purge_file(Scope.t() | nil, StoredFile.t()) :: :ok | {:error, term()}
  def admin_purge_file(scope, %StoredFile{} = file) do
    if Scope.superadmin?(scope) do
      with :ok <- PurgeDeleted.purge_one(file) do
        Audit.log(scope, "file.purged", {"stored_file", file.id},
          metadata: %{"uploader" => file.uploader, "provider" => file.storage_provider}
        )

        :ok
      end
    else
      {:error, :unauthorized}
    end
  end

  ## Helpers (also used by GoodBaseWeb)

  @doc """
  Normalizes and validates a client filename using `Waffle.LiveView.validate/1`
  rules (no path separators, not `.` or `..`, no control chars, max 240 bytes).
  """
  @spec sanitize_filename(term()) :: {:ok, String.t()} | {:error, :invalid_filename}
  def sanitize_filename(name) when is_binary(name) do
    case Waffle.LiveView.validate(%{client_name: name}) do
      :ok ->
        clean =
          name
          |> String.replace("\\", "/")
          |> Path.basename()
          |> String.trim()

        {:ok, clean}

      {:error, _err} ->
        {:error, :invalid_filename}
    end
  end

  def sanitize_filename(_other), do: {:error, :invalid_filename}

  @doc """
  Chooses a safe `Content-Disposition` (`:inline` or `:attachment`) for
  `content_type`. Active formats such as SVG and HTML always return `:attachment`.
  """
  @spec safe_disposition(String.t(), :inline | :attachment | nil) :: :inline | :attachment
  def safe_disposition(content_type, requested \\ nil) do
    normalized = content_type |> to_string() |> String.downcase() |> String.split(";") |> hd()

    cond do
      requested == :attachment ->
        :attachment

      MapSet.member?(@inline_safe_content_types, normalized) ->
        :inline

      true ->
        :attachment
    end
  end

  @doc "Formats a `Content-Disposition` header value with a quoted safe filename."
  @spec content_disposition_header(String.t(), String.t(), :inline | :attachment | nil) ::
          String.t()
  def content_disposition_header(content_type, filename, requested \\ nil) do
    disp = safe_disposition(content_type, requested)
    safe_name = filename |> String.replace(["\"", "\\", "\r", "\n"], "_")
    "#{disp}; filename=\"#{safe_name}\""
  end

  ## Private implementation

  defp ensure_enabled do
    if enabled?(), do: :ok, else: {:error, :storage_disabled}
  end

  defp fetch_uploader(key_or_mod) do
    case Catalog.fetch(key_or_mod) do
      {:ok, mod} -> {:ok, mod}
      :error -> {:error, :unknown_uploader}
    end
  end

  defp precheck_upload_auth(%Scope{account: %Account{}} = scope, uploader) do
    case uploader.permission() do
      nil -> check_open_access(scope, "files:upload", uploader, :service_account_upload?)
      permission -> do_precheck_upload_auth(scope, permission)
    end
  end

  defp precheck_upload_auth(scope, uploader),
    do: do_precheck_upload_auth(scope, uploader.permission())

  # Without a permission any member passes. An admin key has no membership, so
  # it needs the general file permission; a service account needs the uploader
  # to accept it.
  defp check_open_access(scope, admin_permission, uploader, accepts) do
    cond do
      Scope.admin_api_key?(scope) -> check_permission(scope, admin_permission)
      is_nil(scope.service_account) and is_nil(scope.service_credential) -> :ok
      not is_nil(scope.execution) and is_nil(scope.service_credential) -> :ok
      accepts_service?(uploader, accepts) -> verify_service(scope)
      true -> {:error, :unauthorized}
    end
  end

  defp accepts_service?(uploader, callback),
    do: function_exported?(uploader, callback, 0) and apply(uploader, callback, [])

  defp verify_service(scope) do
    with {:ok, _resolved} <- Credentials.verify_scope(scope), do: :ok
  end

  defp do_precheck_upload_auth(scope, :superadmin) do
    if Scope.superadmin?(scope) and not Scope.admin_api_key?(scope),
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp do_precheck_upload_auth(%Scope{account: %Account{}} = scope, perm) when is_binary(perm) do
    check_permission(scope, perm)
  end

  defp do_precheck_upload_auth(scope, _perm) do
    if Scope.superadmin?(scope) and not Scope.admin_api_key?(scope),
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp run_upload_transaction(scope, uploader, fun) do
    do_run_upload_transaction(scope, uploader.permission(), uploader, fun)
  end

  defp do_run_upload_transaction(scope, :superadmin, _uploader, fun) do
    if superadmin_session?(scope), do: Repo.transact(fun), else: {:error, :unauthorized}
  end

  defp do_run_upload_transaction(%Scope{account: %Account{}} = scope, perm, _uploader, fun)
       when is_binary(perm) do
    Authorization.permission_transaction(scope, perm, fn _resolved -> fun.() end)
  end

  defp do_run_upload_transaction(%Scope{account: %Account{}} = scope, nil, uploader, fun) do
    cond do
      Scope.admin_api_key?(scope) ->
        Authorization.permission_transaction(scope, "files:upload", fn _resolved -> fun.() end)

      Scope.external_service?(scope) and accepts_service?(uploader, :service_account_upload?) ->
        Authorization.service_transaction(scope, fn _resolved -> fun.() end)

      true ->
        with :ok <- check_open_access(scope, nil, uploader, :service_account_upload?),
             do: Repo.transact(fun)
    end
  end

  defp do_run_upload_transaction(scope, _perm, _uploader, fun) do
    if superadmin_session?(scope), do: Repo.transact(fun), else: {:error, :unauthorized}
  end

  defp superadmin_session?(scope),
    do: Scope.superadmin?(scope) and not Scope.admin_api_key?(scope)

  defp check_read_auth(scope, %StoredFile{} = file) do
    cond do
      Scope.superadmin?(scope) and not Scope.admin_api_key?(scope) ->
        :ok

      match?(%Scope{account: %Account{id: id}} when id == file.account_id, scope) ->
        case Catalog.fetch(file.uploader) do
          {:ok, uploader} -> check_uploader_read_permission(scope, uploader)
          :error -> check_permission(scope, "files:view")
        end

      true ->
        {:error, :unauthorized}
    end
  end

  defp check_uploader_read_permission(scope, uploader) do
    case uploader.read_permission() do
      nil ->
        check_open_access(scope, "files:view", uploader, :service_account_read?)

      :superadmin ->
        {:error, :unauthorized}

      perm when is_binary(perm) ->
        check_permission(scope, perm)
    end
  end

  defp check_permission(scope, perm) do
    case Authorization.authorize(scope, perm) do
      {:ok, _resolved} -> :ok
      {:error, :unauthorized} -> {:error, :unauthorized}
    end
  end

  defp fetch_pending_for_confirm(scope, file_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(file_id || ""),
         %StoredFile{status: "pending"} = file <- Repo.get(StoredFile, uuid),
         true <- owns_pending?(scope, file) do
      {:ok, file}
    else
      _other -> {:error, :not_found}
    end
  end

  defp owns_pending?(%Scope{user: %User{id: uid}} = scope, %StoredFile{
         uploaded_by_id: uid,
         account_id: nil
       }),
       do: Scope.superadmin?(scope)

  defp owns_pending?(scope, file) when not is_nil(file.account_id),
    do: account_id(scope) == file.account_id and uploaded_by?(scope, file)

  defp owns_pending?(_scope, _file), do: false

  defp uploaded_by?(%Scope{user: %User{id: id}}, file), do: file.uploaded_by_id == id

  defp uploaded_by?(scope, file) do
    id = service_account_id(scope, file.account_id)
    not is_nil(id) and file.uploaded_by_service_account_id == id
  end

  defp verify_uploaded_size(uploader, cfg, file, actual_size) do
    limit = uploader.max_file_size() || Config.max_file_size_bytes(cfg)

    if actual_size <= limit do
      :ok
    else
      _ =
        Adapter.delete_key(cfg, file.storage_key, %{uploader: file.uploader, reason: :too_large})

      _ = Repo.delete(file)
      {:error, :too_large}
    end
  end

  defp soft_delete(_scope, %StoredFile{status: "deleted"} = file), do: {:ok, file}

  defp soft_delete(scope, %StoredFile{} = file) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    with {:ok, updated} <- file |> StoredFile.delete_changeset(now) |> Repo.update(),
         :ok <- Lifecycle.after_write(:after_delete, scope, updated) do
      Audit.log(scope, "file.deleted", {"stored_file", updated.id},
        metadata: %{"uploader" => updated.uploader, "provider" => updated.storage_provider}
      )

      {:ok, updated}
    end
  end

  defp build_url_for_file(%StoredFile{} = file, opts) do
    version = Keyword.get(opts, :version, :original)
    key = resolve_version_key(file, version)
    cfg = Config.resolve(provider: file.storage_provider, bucket: file.bucket || "")
    disposition = Keyword.get(opts, :disposition)
    expires_in = Keyword.get(opts, :expires_in, cfg.signed_url_ttl_seconds)

    cond do
      is_nil(key) ->
        {:error, :version_not_found}

      Config.cloud_provider?(cfg) and StoredFile.public?(file) and
          not Keyword.get(opts, :signed, false) ->
        Adapter.public_url(cfg, key)

      Config.remote?(cfg) ->
        header = content_disposition_header(file.content_type, file.filename, disposition)

        Adapter.presigned_get(
          cfg,
          key,
          [
            expires_in: expires_in,
            query_params: [{"response-content-disposition", header}]
          ],
          %{uploader: file.uploader, account_id: file.account_id}
        )

      true ->
        {:ok,
         build_local_url(file,
           version: version,
           disposition: disposition,
           expires_in: expires_in,
           absolute: Keyword.get(opts, :absolute, false)
         )}
    end
  end

  defp build_local_url(%StoredFile{} = file, opts) do
    links =
      :goodbase
      |> Application.get_env(GoodBase.Storage, [])
      |> Keyword.get(:links)

    if is_atom(links) and not is_nil(links) and Code.ensure_loaded?(links) and
         function_exported?(links, :local_url, 2) do
      links.local_url(file, opts)
    else
      "/" <> String.trim_leading(file.storage_key, "/")
    end
  end

  defp resolve_version_key(%StoredFile{storage_key: key}, :original), do: key

  defp resolve_version_key(%StoredFile{variants: variants}, version) when is_map(variants) do
    case Map.get(variants, Atom.to_string(version)) do
      %{"key" => key} when is_binary(key) and key != "" -> key
      _other -> nil
    end
  end

  defp resolve_version_key(_file, _version), do: nil

  defp prepare_waffle_input(%Waffle.File{path: path, file_name: name} = wf)
       when is_binary(path) and is_binary(name) do
    with {:ok, filename} <- sanitize_filename(name),
         {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, sha256} <- sha256_file(path) do
      content_type = MIME.from_path(filename)
      {:ok, %{wf | file_name: filename}, filename, content_type, size, sha256}
    end
  end

  defp prepare_waffle_input(%Waffle.File{binary: binary, file_name: name})
       when is_binary(binary) and is_binary(name) do
    with {:ok, filename} <- sanitize_filename(name) do
      content_type = MIME.from_path(filename)
      sha256 = :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)

      {:ok, %{filename: filename, binary: binary}, filename, content_type, byte_size(binary),
       sha256}
    end
  end

  defp prepare_waffle_input(%Plug.Upload{path: path, filename: name, content_type: ct}) do
    with {:ok, filename} <- sanitize_filename(name),
         {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, sha256} <- sha256_file(path) do
      waffle_file = %Waffle.File{path: path, file_name: filename}
      {:ok, waffle_file, filename, resolve_content_type(ct, filename), size, sha256}
    end
  end

  defp prepare_waffle_input(%{path: path, filename: name} = map) when is_binary(path) do
    with {:ok, filename} <- sanitize_filename(name),
         {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, sha256} <- sha256_file(path) do
      waffle_file = %Waffle.File{path: path, file_name: filename}
      ct = resolve_content_type(Map.get(map, :content_type), filename)
      {:ok, waffle_file, filename, ct, size, sha256}
    end
  end

  defp prepare_waffle_input(%{binary: binary, filename: name} = map) when is_binary(binary) do
    with {:ok, filename} <- sanitize_filename(name) do
      ct = resolve_content_type(Map.get(map, :content_type), filename)
      sha256 = :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
      {:ok, %{filename: filename, binary: binary}, filename, ct, byte_size(binary), sha256}
    end
  end

  defp prepare_waffle_input(_other), do: {:error, :invalid_upload}

  defp sha256_file(path) do
    hash =
      path
      |> File.stream!(65_536)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    {:ok, hash}
  rescue
    e in File.Error -> {:error, e.reason}
  end

  defp collect_variants(uploader, waffle_file, draft, cfg) do
    uploader.versions()
    |> Enum.reject(&(&1 == :original))
    |> Map.new(fn version ->
      key = Adapter.object_key(uploader, version, {waffle_file, draft}, cfg)
      {Atom.to_string(version), %{"key" => key, "content_type" => MIME.from_path(key)}}
    end)
  end

  defp cleanup_draft_objects(cfg, draft, variants) do
    file = %{draft | variants: variants}

    Enum.each(StoredFile.all_keys(file), fn key ->
      _ = Adapter.delete_key(cfg, key, %{uploader: draft.uploader, phase: :rollback})
    end)
  end

  defp build_storage_key(cfg, scope, uploader_key, file_id, filename) do
    build_storage_key_for_account(cfg, account_id(scope), uploader_key, file_id, filename)
  end

  defp build_storage_key_for_account(cfg, acc_id, uploader_key, file_id, filename) do
    owner_segment =
      case acc_id do
        nil -> "system"
        id -> "accounts/#{id}"
      end

    safe_file =
      filename
      |> String.replace(~r/[^a-zA-Z0-9._-]+/, "_")
      |> String.trim("_")
      |> case do
        "" -> "file"
        other -> other
      end

    [cfg.key_prefix, owner_segment, uploader_key, file_id, safe_file]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map(&String.trim(&1, "/"))
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("/")
  end

  defp validate_accept(uploader, filename, content_type) do
    case uploader.accept() do
      :any ->
        :ok

      allowed when is_list(allowed) ->
        ext = filename |> Path.extname() |> String.downcase()
        ct = String.downcase(content_type)

        if Enum.any?(allowed, &accept_matches?(&1, ext, ct)) do
          :ok
        else
          {:error, :not_accepted}
        end
    end
  end

  defp accept_matches?("." <> _ = ext_rule, ext, _ct), do: String.downcase(ext_rule) == ext

  defp accept_matches?(mime_rule, _ext, ct) do
    rule = String.downcase(mime_rule)

    if String.ends_with?(rule, "/*") do
      prefix = String.trim_trailing(rule, "*")
      String.starts_with?(ct, prefix)
    else
      rule == ct
    end
  end

  defp validate_size(uploader, cfg, byte_size) when is_integer(byte_size) and byte_size >= 0 do
    limit = uploader.max_file_size() || Config.max_file_size_bytes(cfg)
    if byte_size <= limit, do: :ok, else: {:error, :too_large}
  end

  defp validate_size(_uploader, _cfg, _size), do: {:error, :invalid_size}

  defp resolve_content_type(ct, _filename) when is_binary(ct) and ct != "" do
    ct |> String.trim() |> String.downcase()
  end

  defp resolve_content_type(_ct, filename), do: MIME.from_path(filename)

  defp parse_byte_size(n) when is_integer(n) and n >= 0, do: n

  defp parse_byte_size(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, ""} when n >= 0 -> n
      _other -> -1
    end
  end

  defp parse_byte_size(nil), do: 0
  defp parse_byte_size(_other), do: -1

  defp attr(map, key) when is_atom(key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp normalize_metadata(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_metadata(_other), do: %{}

  defp audit_metadata(%StoredFile{} = file, mode) do
    %{
      "uploader" => file.uploader,
      "provider" => file.storage_provider,
      "content_type" => file.content_type,
      "byte_size" => file.byte_size,
      "mode" => mode
    }
  end

  defp account_id(%Scope{account: %Account{id: id}}), do: id
  defp account_id(_scope), do: nil

  defp user_id(%Scope{user: %User{id: id}}), do: id
  defp user_id(_scope), do: nil

  # Only in its own account: the row's key to the service includes the account.
  defp service_account_id(
         %Scope{service_account: %ServiceAccount{id: id}, account: %Account{id: account_id}} =
           scope,
         account_id
       ) do
    if match?({:service_account, _, _}, Scope.principal(scope)), do: id
  end

  defp service_account_id(_scope, _account_id), do: nil

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(val), do: val

  defp validate_list_page_opts(opts) do
    with {:ok, uploader} <- validate_opt_uploader(Keyword.get(opts, :uploader)),
         {:ok, filename} <- validate_opt_filename(Keyword.get(opts, :filename)),
         {:ok, limit} <- validate_opt_limit(Keyword.get(opts, :limit, 50)),
         {:ok, after_id} <- validate_opt_after(Keyword.get(opts, :after)) do
      {:ok, [uploader: uploader, filename: filename, limit: limit, after: after_id]}
    end
  end

  defp validate_opt_uploader(nil), do: {:ok, nil}

  defp validate_opt_uploader(key) when is_binary(key) do
    if uploader_registered?(key), do: {:ok, key}, else: {:error, {:invalid, :uploader}}
  end

  defp validate_opt_uploader(_other), do: {:error, {:invalid, :uploader}}

  defp validate_opt_filename(nil), do: {:ok, nil}
  defp validate_opt_filename(name) when is_binary(name), do: {:ok, name}
  defp validate_opt_filename(_other), do: {:error, {:invalid, :filename}}

  defp validate_opt_limit(limit) when is_integer(limit) and limit in 1..500, do: {:ok, limit}
  defp validate_opt_limit(_other), do: {:error, {:invalid, :limit}}

  defp validate_opt_after(nil), do: {:ok, nil}

  defp validate_opt_after(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, {:invalid, :after}}
    end
  end

  defp uploader_registered?(key) when is_binary(key), do: match?({:ok, _}, Catalog.fetch(key))

  defp apply_after_cursor(query, nil), do: {:ok, query}

  defp apply_after_cursor(query, id) do
    case Repo.one(from f in query, where: f.id == ^id, select: {f.inserted_at, f.id}) do
      nil ->
        {:error, :not_found}

      {inserted_at, cursor_id} ->
        {:ok,
         from(f in query,
           where:
             f.inserted_at < ^inserted_at or
               (f.inserted_at == ^inserted_at and f.id < ^cursor_id)
         )}
    end
  end

  defp maybe_filter_filename(query, value) when is_binary(value) and value != "" do
    pattern = "%" <> escape_like(value) <> "%"
    from(f in query, where: ilike(f.filename, ^pattern))
  end

  defp maybe_filter_filename(query, _value), do: query

  defp maybe_filter_status(query, value) when value in ["pending", "ready", "deleted"] do
    from(f in query, where: f.status == ^value)
  end

  defp maybe_filter_status(query, _value), do: query

  defp maybe_filter_uploader(query, value) when is_binary(value) and value != "" do
    from(f in query, where: f.uploader == ^value)
  end

  defp maybe_filter_uploader(query, _value), do: query

  defp maybe_filter_provider(query, value) when is_binary(value) and value != "" do
    from(f in query, where: f.storage_provider == ^value)
  end

  defp maybe_filter_provider(query, _value), do: query

  defp escape_like(str) do
    str
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp decimal_to_integer(%Decimal{} = d), do: Decimal.to_integer(d)
  defp decimal_to_integer(n) when is_integer(n), do: n
  defp decimal_to_integer(_other), do: 0
end
