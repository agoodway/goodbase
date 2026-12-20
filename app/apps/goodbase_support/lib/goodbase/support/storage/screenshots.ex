defmodule GoodBase.Support.Storage.Screenshots do
  @moduledoc """
  Private `GoodBase.Storage.Uploader` for customer-attached support screenshots.

  Registered under `config :goodbase, :extra_storage_uploaders` when
  `apps/goodbase_support` is active. Requires `support:create` to upload and
  `support:view` to read (superadmins always have read access).
  """

  use GoodBase.Storage.Uploader

  @accepted ~w(.png .jpg .jpeg .webp .gif)
  @max_bytes 5_000_000

  @impl GoodBase.Storage.Uploader
  @doc ~S|Returns `"support_screenshots"`.|
  def key, do: "support_screenshots"

  @impl GoodBase.Storage.Uploader
  @doc "Returns the display name."
  def name, do: "Support screenshots"

  @impl GoodBase.Storage.Uploader
  @doc "Requires `support:create` to attach a screenshot."
  def permission, do: "support:create"

  @impl GoodBase.Storage.Uploader
  @doc "Requires `support:view` to view a screenshot."
  def read_permission, do: "support:view"

  @impl GoodBase.Storage.Uploader
  @doc "Stores screenshots privately behind short-lived signed URLs."
  def visibility, do: :private

  @impl GoodBase.Storage.Uploader
  @doc "Accepts safe raster image formats only."
  def accept, do: @accepted

  @impl GoodBase.Storage.Uploader
  @doc "Caps each screenshot at 5 MB."
  def max_file_size, do: @max_bytes

  @impl GoodBase.Storage.Uploader
  @doc "Allows up to 3 screenshots per submission."
  def max_entries, do: 3
end
