defmodule GoodBase.Support.Storage.Attachments do
  @moduledoc """
  Private `GoodBase.Storage.Uploader` for support chat file attachments
  (screenshots and safe general files) uploaded by customers, anonymous
  visitors, or superadmin support reps.

  Registered under `config :goodbase, :extra_storage_uploaders` when
  `apps/goodbase_support` is active. Requires `support:create` for account-scoped
  uploads and `support:view` for account-scoped reads (superadmins always have
  access; public chat session participants receive short-lived signed URLs after
  session ownership and message visibility are verified).
  """

  use GoodBase.Storage.Uploader

  @accepted ~w(.png .jpg .jpeg .webp .gif .pdf .txt .csv .json .md .zip)
  @max_bytes 10_000_000

  @impl GoodBase.Storage.Uploader
  @doc ~S|Returns `"support_attachments"`.|
  def key, do: "support_attachments"

  @impl GoodBase.Storage.Uploader
  @doc "Returns the display name."
  def name, do: "Support attachments"

  @impl GoodBase.Storage.Uploader
  @doc "Requires `support:create` for account-scoped uploads."
  def permission, do: "support:create"

  @impl GoodBase.Storage.Uploader
  @doc "Requires `support:view` for account-scoped reads."
  def read_permission, do: "support:view"

  @impl GoodBase.Storage.Uploader
  @doc "Stores attachments privately behind short-lived signed URLs."
  def visibility, do: :private

  @impl GoodBase.Storage.Uploader
  @doc "Accepts safe raster images and common diagnostic/document formats (no SVG or HTML)."
  def accept, do: @accepted

  @impl GoodBase.Storage.Uploader
  @doc "Caps each attachment at 10 MB."
  def max_file_size, do: @max_bytes

  @impl GoodBase.Storage.Uploader
  @doc "Allows up to 3 attachments per chat message."
  def max_entries, do: 3
end
