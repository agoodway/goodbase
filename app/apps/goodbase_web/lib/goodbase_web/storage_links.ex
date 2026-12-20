defmodule GoodBaseWeb.StorageLinks do
  @moduledoc """
  `GoodBase.Storage.Links` implementation that signs short-lived download tokens
  for files stored on the local filesystem or in-memory test backend.
  """

  @behaviour GoodBase.Storage.Links

  alias GoodBase.Storage
  alias GoodBase.Storage.StoredFile

  @salt "goodbase:storage:file"
  @max_ttl_seconds 604_800

  @impl true
  @doc """
  Returns a signed `/storage/files/<token>` URL for `file`, prepending the
  endpoint origin when `absolute: true` is passed.
  """
  @spec local_url(StoredFile.t(), keyword()) :: String.t()
  def local_url(%StoredFile{} = file, opts \\ []) do
    version = Keyword.get(opts, :version, :original)
    disposition = Storage.safe_disposition(file.content_type, Keyword.get(opts, :disposition))

    ttl =
      opts |> Keyword.get(:expires_in, Storage.signed_url_ttl_seconds()) |> min(@max_ttl_seconds)

    payload = %{
      "id" => file.id,
      "version" => Atom.to_string(version),
      "disposition" => Atom.to_string(disposition),
      "ttl" => ttl
    }

    token = Phoenix.Token.sign(GoodBaseWeb.Endpoint, @salt, payload)
    path = "/storage/files/#{token}"
    if Keyword.get(opts, :absolute, false), do: GoodBaseWeb.Endpoint.url() <> path, else: path
  end

  @doc "Verifies a signed download token, enforcing both signature and TTL."
  @spec verify_token(String.t()) :: {:ok, map()} | {:error, :invalid | :expired}
  def verify_token(token) when is_binary(token) do
    case Phoenix.Token.verify(GoodBaseWeb.Endpoint, @salt, token, max_age: @max_ttl_seconds) do
      {:ok, %{"ttl" => ttl} = payload} when is_integer(ttl) and ttl > 0 ->
        case Phoenix.Token.verify(GoodBaseWeb.Endpoint, @salt, token, max_age: ttl) do
          {:ok, ^payload} -> {:ok, payload}
          {:error, reason} -> {:error, reason}
        end

      {:ok, _other} ->
        {:error, :invalid}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def verify_token(_other), do: {:error, :invalid}
end
