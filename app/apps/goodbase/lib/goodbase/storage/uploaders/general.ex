defmodule GoodBase.Storage.Uploaders.General do
  @moduledoc """
  Built-in general-purpose uploader (`"general"`) always present in
  `GoodBase.Storage.Catalog`.

  Stores private files, enforces `files:upload` / `files:view`, accepts common
  document and image types, and inherits `storage:max_file_size_mb`.
  """

  use GoodBase.Storage.Uploader

  @accepted ~w(.png .jpg .jpeg .webp .gif .pdf .txt .csv .json .md .zip)

  @impl GoodBase.Storage.Uploader
  @doc ~S|Returns `"general"`.|
  def key, do: "general"

  @impl GoodBase.Storage.Uploader
  @doc "Returns the display name."
  def name, do: "General files"

  @impl GoodBase.Storage.Uploader
  @doc "Accepted file extensions for general uploads."
  def accept, do: @accepted
end
