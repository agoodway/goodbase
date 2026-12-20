defmodule GoodBaseWeb.StorageController do
  @moduledoc """
  Serves files stored on the `local` (dev) or `memory` (test) backends using
  short-lived tokens signed by `GoodBaseWeb.StorageLinks`.
  """

  use GoodBaseWeb, :controller

  alias GoodBase.Storage
  alias GoodBase.Storage.StoredFile
  alias GoodBaseWeb.StorageLinks

  @doc "Streams the file named by the signed `token` if still valid and `ready`."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, %{"token" => token}) do
    with {:ok, %{"id" => id, "version" => version_str, "disposition" => disp_str}} <-
           StorageLinks.verify_token(token),
         {:ok, %StoredFile{status: "ready"} = file} <- Storage.get_file_admin(id),
         {:ok, version} <- resolve_version(file, version_str),
         {:ok, binary} <- Storage.read_local_object(file, version) do
      requested_disp = if disp_str == "inline", do: :inline, else: :attachment

      {disposition, content_type} =
        safe_response_headers(file.content_type, requested_disp)

      conn
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("cache-control", "private, no-store")
      |> send_download({:binary, binary},
        filename: file.filename,
        content_type: content_type,
        disposition: disposition,
        charset: nil
      )
    else
      _other ->
        conn
        |> put_status(:not_found)
        |> put_resp_content_type("text/plain")
        |> send_resp(404, "File not found")
    end
  end

  defp resolve_version(_file, "original"), do: {:ok, :original}

  defp resolve_version(%StoredFile{variants: variants}, version_str)
       when is_map(variants) and is_binary(version_str) do
    if Map.has_key?(variants, version_str) do
      {:ok, String.to_existing_atom(version_str)}
    else
      {:error, :not_found}
    end
  rescue
    ArgumentError -> {:error, :not_found}
  end

  defp resolve_version(_file, _version), do: {:error, :not_found}

  defp safe_response_headers(content_type, :inline) do
    case safe_inline_content_type(content_type) do
      {:ok, mime} -> {:inline, mime}
      :error -> {:attachment, "application/octet-stream"}
    end
  end

  defp safe_response_headers(_content_type, _disposition) do
    {:attachment, "application/octet-stream"}
  end

  defp safe_inline_content_type("image/png"), do: {:ok, "image/png"}
  defp safe_inline_content_type("image/jpeg"), do: {:ok, "image/jpeg"}
  defp safe_inline_content_type("image/webp"), do: {:ok, "image/webp"}
  defp safe_inline_content_type("image/gif"), do: {:ok, "image/gif"}
  defp safe_inline_content_type("image/avif"), do: {:ok, "image/avif"}
  defp safe_inline_content_type("application/pdf"), do: {:ok, "application/pdf"}
  defp safe_inline_content_type("text/plain"), do: {:ok, "text/plain"}
  defp safe_inline_content_type(_other), do: :error
end
