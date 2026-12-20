defmodule GoodBase.Storage.Links do
  @moduledoc """
  Behaviour for building signed download URLs for files stored on the local
  filesystem or in-memory test backend.

  Configured with `config :goodbase, GoodBase.Storage, links: GoodBaseWeb.StorageLinks`,
  keeping `apps/goodbase` free of any dependency on `apps/goodbase_web`.
  """

  alias GoodBase.Storage.StoredFile

  @doc """
  Returns a signed download URL (a relative path such as `"/storage/files/<token>"`,
  or an absolute URL when `absolute: true` is passed in `opts`) for `file`.
  """
  @callback local_url(StoredFile.t(), keyword()) :: String.t()
end
