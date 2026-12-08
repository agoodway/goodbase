defmodule GoodBaseWeb.NotFoundError do
  @moduledoc """
  Raised to answer a request with a 404.

  Used where a page must look as if it does not exist: an entry that is
  missing, or an admin route requested by someone who is not a superadmin.
  """
  defexception message: "Not found", plug_status: 404
end
