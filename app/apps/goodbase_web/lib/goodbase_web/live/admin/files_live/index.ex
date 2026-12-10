defmodule GoodBaseWeb.Admin.FilesLive.Index do
  @moduledoc """
  Superadmin file storage console at `/admin/files`.

  Shows installation-wide `GoodBase.Storage.StoredFile` records with summary
  stats, LiveFilter filtering (filename, status, uploader, provider), a slide-over
  inspection sheet, signed download links, soft-delete / purge actions, and a
  live upload modal using `GoodBaseWeb.Storage.Upload` and `<.upload>`.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Storage
  alias GoodBase.Storage.{Catalog, Config, StoredFile}
  alias GoodBaseWeb.Storage.Upload

  @page_size 100

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Files",
       upload_open?: false,
       inspecting: nil,
       inspecting_url: nil,
       deleting: nil,
       purging: nil,
       filter_params: %{}
     )
     |> stream_configure(:files, dom_id: &"admin-file-#{&1.id}")
     |> Upload.allow_storage_upload(:admin_file, "general")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    config = filter_config()
    strings = Map.filter(params, fn {_key, value} -> is_binary(value) end)
    {parsed, _other} = LiveFilter.from_params(strings, config)
    filters = offered_filters(parsed)

    {:noreply,
     socket
     |> LiveFilter.init(config, filters)
     |> assign(:filter_params, filters_to_opts(filters))
     |> reload()}
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    {:noreply, push_patch(socket, to: ~p"/admin/files?#{params}")}
  end

  @impl true
  def handle_event("open_upload", _params, socket) do
    {:noreply, assign(socket, :upload_open?, true)}
  end

  def handle_event("close_upload", _params, socket) do
    {:noreply, assign(socket, :upload_open?, false)}
  end

  def handle_event("validate_upload", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("cancel-upload", %{"ref" => ref}, socket) when is_binary(ref) do
    {:noreply,
     Upload.cancel_storage_upload(socket, :admin_file, ref, socket.assigns.current_scope)}
  end

  def handle_event("save_upload", _params, socket) do
    case Upload.consume_storage_uploads(socket, :admin_file, socket.assigns.current_scope) do
      {:ok, [], socket} ->
        {:noreply, put_flash(socket, :error, "Choose at least one file to upload.")}

      {:ok, uploaded, socket} ->
        count = length(uploaded)
        noun = if count == 1, do: "file", else: "files"

        {:noreply,
         socket
         |> assign(:upload_open?, false)
         |> reload()
         |> put_flash(:info, "Uploaded #{count} #{noun}.")}

      {:error, reason, socket} ->
        {:noreply, put_flash(socket, :error, "Upload failed: #{format_error(reason)}.")}
    end
  end

  def handle_event("inspect", %{"id" => id}, socket) when is_binary(id) do
    case Storage.get_file_admin(id) do
      {:ok, file} ->
        url =
          case Storage.admin_url(socket.assigns.current_scope, file) do
            {:ok, signed_url} -> signed_url
            {:error, _reason} -> nil
          end

        {:noreply, assign(socket, inspecting: file, inspecting_url: url)}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "File not found.")}
    end
  end

  def handle_event("close_inspect", _params, socket) do
    {:noreply, assign(socket, inspecting: nil, inspecting_url: nil)}
  end

  def handle_event("ask_delete", %{"id" => id}, socket) when is_binary(id) do
    case Storage.get_file_admin(id) do
      {:ok, file} -> {:noreply, assign(socket, :deleting, file)}
      {:error, :not_found} -> {:noreply, put_flash(socket, :error, "File not found.")}
    end
  end

  def handle_event("cancel_delete", _params, socket) do
    {:noreply, assign(socket, :deleting, nil)}
  end

  def handle_event(
        "confirm_delete",
        _params,
        %{assigns: %{deleting: %StoredFile{} = file}} = socket
      ) do
    case Storage.admin_delete_file(socket.assigns.current_scope, file) do
      {:ok, updated} ->
        inspecting =
          if socket.assigns.inspecting && socket.assigns.inspecting.id == updated.id,
            do: updated,
            else: socket.assigns.inspecting

        {:noreply,
         socket
         |> assign(deleting: nil, inspecting: inspecting, inspecting_url: nil)
         |> reload()
         |> put_flash(:info, "Marked #{file.filename} for deletion.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:deleting, nil)
         |> put_flash(:error, "Could not delete file: #{format_error(reason)}.")}
    end
  end

  def handle_event("ask_purge", %{"id" => id}, socket) when is_binary(id) do
    case Storage.get_file_admin(id) do
      {:ok, file} -> {:noreply, assign(socket, :purging, file)}
      {:error, :not_found} -> {:noreply, put_flash(socket, :error, "File not found.")}
    end
  end

  def handle_event("cancel_purge", _params, socket) do
    {:noreply, assign(socket, :purging, nil)}
  end

  def handle_event(
        "confirm_purge",
        _params,
        %{assigns: %{purging: %StoredFile{} = file}} = socket
      ) do
    case Storage.admin_purge_file(socket.assigns.current_scope, file) do
      :ok ->
        inspecting =
          if socket.assigns.inspecting && socket.assigns.inspecting.id == file.id,
            do: nil,
            else: socket.assigns.inspecting

        {:noreply,
         socket
         |> assign(purging: nil, inspecting: inspecting, inspecting_url: nil)
         |> reload()
         |> put_flash(:info, "Permanently purged #{file.filename}.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:purging, nil)
         |> put_flash(:error, "Could not purge file: #{format_error(reason)}.")}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp reload(socket) do
    opts = Keyword.put(socket.assigns.filter_params, :limit, @page_size)
    rows = Storage.list_all_files(opts)
    stats = Storage.admin_stats()
    cfg = Storage.config()

    socket
    |> assign(
      empty?: rows == [],
      stats: stats,
      storage_config: cfg,
      storage_enabled?: cfg.enabled
    )
    |> stream(:files, rows, reset: true)
  end

  defp filter_config do
    [
      LiveFilter.text(:filename,
        label: "Filename",
        operators: [:ilike],
        default_operator: :ilike,
        always_on: true
      ),
      LiveFilter.select(:status,
        label: "Status",
        operators: [:eq],
        default_operator: :eq,
        options: [
          {"Ready", "ready"},
          {"Pending", "pending"},
          {"Deleted", "deleted"}
        ]
      ),
      LiveFilter.select(:uploader,
        label: "Uploader",
        operators: [:eq],
        default_operator: :eq,
        options: Catalog.options()
      ),
      LiveFilter.select(:provider,
        label: "Provider",
        operators: [:eq],
        default_operator: :eq,
        options: Enum.map(Config.providers(), &{provider_label(&1), &1})
      )
    ]
  end

  defp offered_filters(filters) do
    Enum.flat_map(filters, fn filter ->
      cond do
        filter.operator in filter.config.operators -> [filter]
        filter.config.always_on -> [LiveFilter.Filter.new(filter.config)]
        true -> []
      end
    end)
  end

  defp filters_to_opts(filters) do
    Enum.reduce(filters, [], fn filter, acc ->
      case {filter.field, filter.value} do
        {:filename, value} when is_binary(value) and value != "" ->
          Keyword.put(acc, :filename, String.replace(value, <<0>>, ""))

        {:status, value} when value in ["ready", "pending", "deleted"] ->
          Keyword.put(acc, :status, value)

        {:uploader, value} when is_binary(value) and value != "" ->
          Keyword.put(acc, :uploader, value)

        {:provider, value} when is_binary(value) and value != "" ->
          Keyword.put(acc, :provider, value)

        _other ->
          acc
      end
    end)
  end

  defp provider_label("local"), do: "Local disk"
  defp provider_label("s3"), do: "Amazon S3"
  defp provider_label("r2"), do: "Cloudflare R2"
  defp provider_label("tigris"), do: "Tigris"
  defp provider_label("custom"), do: "Custom S3"
  defp provider_label("memory"), do: "Memory"
  defp provider_label(other), do: other

  defp status_kind("ready"), do: "primary"
  defp status_kind("deleted"), do: "error"
  defp status_kind(_other), do: "neutral"

  defp status_label("ready"), do: "Ready"
  defp status_label("pending"), do: "Pending"
  defp status_label("deleted"), do: "Deleted"
  defp status_label(other), do: other

  defp format_bytes(bytes) when bytes >= 1_000_000_000,
    do: "#{Float.round(bytes / 1_000_000_000, 2)} GB"

  defp format_bytes(bytes) when bytes >= 1_000_000,
    do: "#{Float.round(bytes / 1_000_000, 1)} MB"

  defp format_bytes(bytes) when bytes >= 1_000,
    do: "#{Float.round(bytes / 1_000, 1)} KB"

  defp format_bytes(bytes), do: "#{bytes} B"

  defp format_timestamp(nil), do: "—"
  defp format_timestamp(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  defp format_error(:storage_disabled), do: "file uploads are disabled in Settings"
  defp format_error(:too_large), do: "file exceeds the configured size limit"
  defp format_error(:not_accepted), do: "file type is not accepted"
  defp format_error(:unauthorized), do: "unauthorized"
  defp format_error(reason), do: inspect(reason)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Files" active={:files}>
      <:actions>
        <.button
          id="admin-files-settings-link"
          navigate={~p"/admin/settings?section=storage"}
          variant="outline"
          size="sm"
        >
          Storage settings
        </.button>
        <.button
          id="admin-files-upload-btn"
          type="button"
          variant="primary"
          size="sm"
          icon="hero-arrow-up-tray-mini"
          phx-click="open_upload"
        >
          Upload file
        </.button>
      </:actions>

      <div id="admin-files-stats">
        <.stats>
          <:stat label="Ready files">
            {@stats.ready_count}
          </:stat>
          <:stat label="Stored size">
            {format_bytes(@stats.ready_bytes)}
          </:stat>
          <:stat
            label="Active backend"
            description={
              if(@storage_config.bucket != "",
                do: "Bucket: #{@storage_config.bucket}",
                else: if(@storage_enabled?, do: "Uploads enabled", else: "Uploads paused")
              )
            }
          >
            {provider_label(@storage_config.provider)}
          </:stat>
          <:stat label="Pending / deleted" description="Swept automatically by PgFlow">
            {"#{@stats.pending_count} / #{@stats.deleted_count}"}
          </:stat>
        </.stats>
      </div>

      <div id="admin-files-filters" class="flex flex-wrap items-center gap-2">
        <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
      </div>

      <.table id="admin-files" rows={@streams.files}>
        <:col :let={{_id, file}} label="File">
          <div class="min-w-0">
            <div class="truncate font-medium">{file.filename}</div>
            <div class="truncate font-mono text-xs text-muted">{file.content_type}</div>
          </div>
        </:col>
        <:col :let={{_id, file}} label="Uploader">
          <.tag>{file.uploader}</.tag>
        </:col>
        <:col :let={{_id, file}} label="Account">
          <%= if file.account do %>
            <span class="font-mono text-xs">{file.account.slug}</span>
          <% else %>
            <span class="text-xs text-muted">System</span>
          <% end %>
        </:col>
        <:col :let={{_id, file}} label="Size">
          <span class="font-mono text-xs tabular-nums">{format_bytes(file.byte_size)}</span>
        </:col>
        <:col :let={{_id, file}} label="Provider">
          <span class="font-mono text-xs">{provider_label(file.storage_provider)}</span>
        </:col>
        <:col :let={{_id, file}} label="Status">
          <.status_badge kind={status_kind(file.status)}>{status_label(file.status)}</.status_badge>
        </:col>
        <:col :let={{_id, file}} label="Uploaded">
          <span class="font-mono text-xs tabular-nums text-muted">
            {format_timestamp(file.inserted_at)}
          </span>
        </:col>
        <:action :let={{_id, file}}>
          <.button
            id={"inspect-file-#{file.id}"}
            type="button"
            variant="ghost"
            size="sm"
            phx-click="inspect"
            phx-value-id={file.id}
            aria-label={"Inspect #{file.filename}"}
          >
            Inspect
          </.button>
          <.button
            :if={file.status == "ready"}
            id={"delete-file-#{file.id}"}
            type="button"
            variant="ghost"
            size="sm"
            phx-click="ask_delete"
            phx-value-id={file.id}
            aria-label={"Delete #{file.filename}"}
          >
            Delete
          </.button>
          <.button
            :if={file.status in ["deleted", "pending"]}
            id={"purge-file-#{file.id}"}
            type="button"
            variant="ghost"
            size="sm"
            phx-click="ask_purge"
            phx-value-id={file.id}
            aria-label={"Purge #{file.filename}"}
          >
            Purge
          </.button>
        </:action>
      </.table>

      <.empty_state :if={@empty?} id="admin-files-empty" icon="hero-folder-open" title="No files yet">
        Upload a file to test the configured backend, or clear the active filters.
        <:actions>
          <.button
            id="admin-files-empty-upload"
            type="button"
            variant="primary"
            size="sm"
            icon="hero-arrow-up-tray-mini"
            phx-click="open_upload"
          >
            Upload file
          </.button>
        </:actions>
      </.empty_state>

      <.editor_dialog
        :if={@upload_open?}
        id="admin-upload-dialog"
        title="Upload file"
        on_cancel="close_upload"
      >
        <form
          id="admin-upload-form"
          phx-change="validate_upload"
          phx-submit="save_upload"
          class="space-y-4"
        >
          <.upload
            upload={@uploads.admin_file}
            label="Files"
            hint={"Stored with the \"general\" uploader on #{provider_label(@storage_config.provider)}."}
            preview
            disabled={not @storage_enabled?}
            disabled_reason="File uploads are disabled in Storage settings."
          />
          <.dialog_actions>
            <.button type="button" variant="ghost" phx-click="close_upload">Cancel</.button>
            <.button
              id="admin-upload-submit"
              variant="primary"
              disabled={not @storage_enabled? or @uploads.admin_file.entries == []}
              phx-disable-with="Uploading..."
            >
              Upload file
            </.button>
          </.dialog_actions>
        </form>
      </.editor_dialog>

      <.sheet
        :if={@inspecting}
        id="admin-file-sheet"
        title={@inspecting.filename}
        on_cancel="close_inspect"
      >
        <:description>
          Uploaded {format_timestamp(@inspecting.inserted_at)} via {@inspecting.uploader}.
        </:description>

        <.list>
          <:item title="ID"><code class="font-mono text-xs">{@inspecting.id}</code></:item>
          <:item title="Status">
            <.status_badge kind={status_kind(@inspecting.status)}>
              {status_label(@inspecting.status)}
            </.status_badge>
          </:item>
          <:item title="Provider">{provider_label(@inspecting.storage_provider)}</:item>
          <:item :if={@inspecting.bucket} title="Bucket">
            <code class="font-mono text-xs">{@inspecting.bucket}</code>
          </:item>
          <:item title="Storage key">
            <code class="break-all font-mono text-xs">{@inspecting.storage_key}</code>
          </:item>
          <:item title="Content type">
            <code class="font-mono text-xs">{@inspecting.content_type}</code>
          </:item>
          <:item title="Size">
            <span class="font-mono text-xs">{format_bytes(@inspecting.byte_size)}</span>
          </:item>
          <:item title="Visibility">{@inspecting.visibility}</:item>
          <:item title="Account">
            {if(@inspecting.account, do: @inspecting.account.slug, else: "System")}
          </:item>
          <:item title="Uploaded by">
            {if(@inspecting.uploaded_by, do: @inspecting.uploaded_by.email, else: "—")}
          </:item>
          <:item :if={@inspecting.etag} title="ETag">
            <code class="break-all font-mono text-xs">{@inspecting.etag}</code>
          </:item>
          <:item :if={@inspecting.checksum_sha256} title="SHA-256">
            <code class="break-all font-mono text-xs">{@inspecting.checksum_sha256}</code>
          </:item>
          <:item :if={@inspecting.deleted_at} title="Deleted at">
            <span class="font-mono text-xs">{format_timestamp(@inspecting.deleted_at)}</span>
          </:item>
        </.list>

        <:footer>
          <.button
            :if={@inspecting_url}
            id="admin-file-download"
            href={@inspecting_url}
            target="_blank"
            rel="noopener noreferrer"
            variant="primary"
            size="sm"
            icon="hero-arrow-down-tray-mini"
          >
            Download
          </.button>
          <.button
            :if={@inspecting.status == "ready"}
            id="admin-file-sheet-delete"
            type="button"
            variant="outline"
            size="sm"
            phx-click="ask_delete"
            phx-value-id={@inspecting.id}
          >
            Delete
          </.button>
          <.button
            :if={@inspecting.status in ["deleted", "pending"]}
            id="admin-file-sheet-purge"
            type="button"
            variant="danger"
            size="sm"
            phx-click="ask_purge"
            phx-value-id={@inspecting.id}
          >
            Purge now
          </.button>
        </:footer>
      </.sheet>

      <.confirm_dialog
        :if={@deleting}
        id="confirm-delete-file"
        title="Delete file"
        confirm_label="Delete file"
        destructive
        on_confirm="confirm_delete"
        on_cancel="cancel_delete"
      >
        Mark <strong>{@deleting.filename}</strong>
        as deleted? Its object will be removed from {provider_label(@deleting.storage_provider)} after the retention window ({@storage_config.deleted_retention_days} days).
      </.confirm_dialog>

      <.confirm_dialog
        :if={@purging}
        id="confirm-purge-file"
        title="Purge file"
        confirm_label="Purge file"
        destructive
        on_confirm="confirm_purge"
        on_cancel="cancel_purge"
      >
        Permanently delete <strong>{@purging.filename}</strong>
        and its stored bytes from {provider_label(@purging.storage_provider)}? This cannot be undone.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end
end
