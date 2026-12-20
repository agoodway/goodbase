defmodule GoodBaseWeb.Storage.Upload do
  @moduledoc """
  LiveView helpers connecting `GoodBaseWeb.Components.Forms.upload/1` to
  `GoodBase.Storage`.

  Supports both direct-to-cloud presigned `PUT` uploads (S3, R2, Tigris, custom)
  and server-side uploads through `Waffle.LiveView`, selecting the right mode
  automatically from `GoodBase.Storage.direct_upload?/1`.

  ## Example

      def mount(_params, _session, socket) do
        {:ok, GoodBaseWeb.Storage.Upload.allow_storage_upload(socket, :attachment, "general")}
      end

      def handle_event("cancel-upload", %{"ref" => ref, "name" => name}, socket) do
        {:noreply,
         GoodBaseWeb.Storage.Upload.cancel_storage_upload(
           socket,
           String.to_existing_atom(name),
           ref,
           socket.assigns.current_scope
         )}
      end

      def handle_event("save", _params, socket) do
        case GoodBaseWeb.Storage.Upload.consume_storage_uploads(
               socket,
               :attachment,
               socket.assigns.current_scope
             ) do
          {:ok, files, socket} -> {:noreply, assign(socket, :files, files)}
          {:error, reason, socket} -> {:noreply, put_flash(socket, :error, "Upload failed: \#{reason}")}
        end
      end
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [allow_upload: 3, cancel_upload: 3, consume_uploaded_entries: 3]

  alias GoodBase.Accounts.Scope
  alias GoodBase.Storage
  alias GoodBase.Storage.{Catalog, StoredFile}

  @assign_key :goodbase_storage_uploads

  @doc """
  Configures a LiveView upload for `uploader_key_or_mod`.

  Pulls `accept`, `max_entries`, and `max_file_size` from the uploader and
  `storage:max_file_size_mb`, attaches `Waffle.LiveView.validate/1`, and wires
  presigned `PUT` external uploads automatically when a cloud provider and
  `storage:direct_uploads` are active.
  """
  @spec allow_storage_upload(
          Phoenix.LiveView.Socket.t(),
          atom(),
          String.t() | module(),
          keyword()
        ) :: Phoenix.LiveView.Socket.t()
  def allow_storage_upload(socket, name, uploader_key_or_mod, opts \\ []) when is_atom(name) do
    uploader = Catalog.fetch!(uploader_key_or_mod)
    direct? = Keyword.get(opts, :direct, Storage.direct_upload?(uploader))

    accept = Keyword.get(opts, :accept, uploader.accept())
    max_entries = Keyword.get(opts, :max_entries, uploader.max_entries())
    max_file_size = Keyword.get(opts, :max_file_size, Storage.max_file_size(uploader))
    auto_upload = Keyword.get(opts, :auto_upload, false)

    upload_opts =
      [
        accept: accept,
        max_entries: max_entries,
        max_file_size: max_file_size,
        auto_upload: auto_upload,
        validator: &Waffle.LiveView.validate/1
      ]
      |> maybe_put_external(direct?, name, uploader)

    state = %{
      uploader: uploader,
      direct?: direct?,
      pending_refs: %{}
    }

    uploads_state =
      socket.assigns
      |> Map.get(@assign_key, %{})
      |> Map.put(name, state)

    socket
    |> assign(@assign_key, uploads_state)
    |> allow_upload(name, upload_opts)
  end

  @doc """
  Consumes completed entries for `name`, storing them through Waffle (server
  mode) or confirming them via `HeadObject` (direct PUT mode).

  Returns `{:ok, [StoredFile.t()], socket}` or `{:error, reason, socket}`.
  """
  @spec consume_storage_uploads(
          Phoenix.LiveView.Socket.t(),
          atom(),
          Scope.t() | nil,
          keyword()
        ) ::
          {:ok, [StoredFile.t()], Phoenix.LiveView.Socket.t()}
          | {:error, term(), Phoenix.LiveView.Socket.t()}
  def consume_storage_uploads(socket, name, scope, opts \\ []) when is_atom(name) do
    state = fetch_state!(socket, name)

    results =
      consume_uploaded_entries(socket, name, fn meta, entry ->
        result =
          if state.direct? do
            confirm_direct_entry(scope, meta, opts)
          else
            consume_server_entry(scope, state.uploader, meta, entry, opts)
          end

        {:ok, result}
      end)

    socket = clear_pending_refs(socket, name)

    case Enum.split_with(results, &match?({:ok, _}, &1)) do
      {ok_list, []} ->
        {:ok, Enum.map(ok_list, fn {:ok, file} -> file end), socket}

      {_ok_list, [{:error, reason} | _]} ->
        {:error, reason, socket}
    end
  end

  @doc """
  Cancels a LiveView upload entry and removes any reserved `pending` row if
  direct-to-cloud presigning already ran for `ref`.
  """
  @spec cancel_storage_upload(
          Phoenix.LiveView.Socket.t(),
          atom(),
          String.t(),
          Scope.t() | nil
        ) :: Phoenix.LiveView.Socket.t()
  def cancel_storage_upload(socket, name, ref, scope) when is_atom(name) and is_binary(ref) do
    socket =
      case get_in(socket.assigns, [@assign_key, name, :pending_refs, ref]) do
        nil ->
          socket

        file_id ->
          _ = Storage.cancel_pending_upload(scope, file_id)
          drop_pending_ref(socket, name, ref)
      end

    cancel_upload(socket, name, ref)
  end

  @doc """
  Maps a `StoredFile` into the plain attribute map expected by
  `GoodBaseWeb.Components.Forms.upload/1`'s `:files` attribute.
  """
  @spec present_file(Scope.t() | nil, StoredFile.t(), keyword()) :: map()
  def present_file(scope, %StoredFile{} = file, opts \\ []) do
    url =
      case Storage.url(scope, file, opts) do
        {:ok, signed_url} -> signed_url
        {:error, _reason} -> nil
      end

    %{
      id: file.id,
      filename: file.filename,
      byte_size: file.byte_size,
      content_type: file.content_type,
      url: url,
      image?: is_binary(file.content_type) and String.starts_with?(file.content_type, "image/")
    }
  end

  defp maybe_put_external(opts, false, _name, _uploader), do: opts

  defp maybe_put_external(opts, true, name, uploader) do
    Keyword.put(opts, :external, fn entry, socket ->
      presign_entry(entry, socket, name, uploader)
    end)
  end

  defp presign_entry(entry, socket, name, uploader) do
    attrs = %{
      filename: entry.client_name,
      content_type: entry.client_type,
      byte_size: entry.client_size
    }

    case Storage.prepare_upload(socket.assigns[:current_scope], uploader, attrs) do
      {:ok, file, presign} ->
        socket = put_pending_ref(socket, name, entry.ref, file.id)

        meta = %{
          uploader: "GoodBaseS3",
          url: presign.url,
          headers: presign.headers,
          file_id: file.id
        }

        {:ok, meta, socket}

      {:error, reason} ->
        {:error, reason, socket}
    end
  end

  defp confirm_direct_entry(scope, %{file_id: file_id}, opts) do
    Storage.confirm_upload(scope, file_id, opts)
  end

  defp confirm_direct_entry(_scope, _meta, _opts), do: {:error, :verification_failed}

  defp consume_server_entry(scope, uploader, meta, entry, opts) do
    {:ok, %Waffle.File{} = waffle_file} = Waffle.LiveView.consume_entry(meta, entry, :copy)

    if Keyword.get(opts, :unscoped, false) do
      unscoped_opts =
        opts
        |> Keyword.delete(:unscoped)
        |> Keyword.put_new(:scope, scope)

      Storage.upload_unscoped_file(uploader, waffle_file, unscoped_opts)
    else
      Storage.upload_file(scope, uploader, waffle_file, opts)
    end
  end

  defp fetch_state!(socket, name) do
    case get_in(socket.assigns, [@assign_key, name]) do
      nil ->
        raise ArgumentError,
              "no storage upload #{inspect(name)} configured; call allow_storage_upload/4 first"

      state ->
        state
    end
  end

  defp put_pending_ref(socket, name, ref, file_id) do
    uploads = Map.get(socket.assigns, @assign_key, %{})

    updated =
      Map.update!(uploads, name, fn state ->
        %{state | pending_refs: Map.put(state.pending_refs, ref, file_id)}
      end)

    assign(socket, @assign_key, updated)
  end

  defp drop_pending_ref(socket, name, ref) do
    uploads = Map.get(socket.assigns, @assign_key, %{})

    updated =
      Map.update!(uploads, name, fn state ->
        %{state | pending_refs: Map.delete(state.pending_refs, ref)}
      end)

    assign(socket, @assign_key, updated)
  end

  defp clear_pending_refs(socket, name) do
    uploads = Map.get(socket.assigns, @assign_key, %{})

    updated =
      Map.update!(uploads, name, fn state ->
        %{state | pending_refs: %{}}
      end)

    assign(socket, @assign_key, updated)
  end
end
