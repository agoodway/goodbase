defmodule GoodBaseWeb.BearerToken do
  @moduledoc """
  Reads the bearer token from a request's `Authorization` header.

  It only parses the header. The caller verifies the token and writes the
  error response.
  """

  @doc """
  Returns the token of the request's one `Authorization: Bearer <token>` header.

  The scheme is case-insensitive and spaces around the token are dropped.
  `:missing` means there is no `Authorization` header. `:invalid` means there
  are several, the scheme is not bearer, or the token is empty.
  """
  @spec fetch(Plug.Conn.t()) :: {:ok, String.t()} | :missing | :invalid
  def fetch(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      [] -> :missing
      [header] -> parse(header)
      _several -> :invalid
    end
  end

  defp parse(header) do
    with [scheme, value] <- String.split(header, " ", parts: 2),
         "bearer" <- String.downcase(scheme),
         token when token != "" <- String.trim(value) do
      {:ok, token}
    else
      _ -> :invalid
    end
  end
end
