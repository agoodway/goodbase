defmodule GoodBase.Oauth.Lifetimes do
  @moduledoc """
  How long OAuth tokens last, in seconds:

      config :goodbase, GoodBase.Oauth,
        access_token_ttl_seconds: 3_600,
        refresh_token_ttl_seconds: 2_592_000,
        service_token_ttl_seconds: 900

  The service lifetime is for service accounts and is read for every token. The
  other two are for all other clients. Boruta reads them from the client's row,
  so `GoodBase.Oauth.Provisioning.provision/0` updates existing rows.
  """

  import Ecto.Query

  alias Boruta.Ecto.Client
  alias GoodBase.Oauth.Clients
  alias GoodBase.Repo

  @minimum 60
  @defaults [
    access_token_ttl_seconds: 3_600,
    refresh_token_ttl_seconds: 2_592_000,
    service_token_ttl_seconds: 900
  ]

  @doc "Lifetime of a service account's access token, before its credential's expiry."
  @spec service_token() :: pos_integer()
  def service_token, do: get(:service_token_ttl_seconds)

  @doc "Boruta client attributes for every client that is not a service account's."
  @spec client_attrs() :: %{access_token_ttl: pos_integer(), refresh_token_ttl: pos_integer()}
  def client_attrs do
    %{
      access_token_ttl: get(:access_token_ttl_seconds),
      refresh_token_ttl: get(:refresh_token_ttl_seconds)
    }
  end

  @doc "Checks the configured lifetimes, also against Boruta's own `max_ttl`."
  @spec validate() :: :ok | {:error, String.t()}
  def validate do
    access_max = Boruta.Config.access_token_max_ttl()

    with :ok <- within(:access_token_ttl_seconds, @minimum, access_max),
         :ok <- within(:service_token_ttl_seconds, @minimum, access_max) do
      within(
        :refresh_token_ttl_seconds,
        get(:access_token_ttl_seconds),
        Boruta.Config.refresh_token_max_ttl()
      )
    end
  end

  @doc "Raises when a configured lifetime is invalid. Skipped while OAuth is off."
  @spec validate!() :: :ok
  def validate! do
    with true <- GoodBase.Oauth.enabled?(),
         {:error, message} <- validate() do
      raise ArgumentError, message
    else
      _ -> :ok
    end
  end

  @doc "Gives existing clients the configured lifetimes, except service accounts' clients."
  @spec reconcile() :: :ok
  def reconcile do
    %{access_token_ttl: access, refresh_token_ttl: refresh} = client_attrs()

    query =
      from c in Client,
        where: fragment("coalesce(?->>'identity_basis', '') <> 'service_account'", c.metadata),
        where: c.access_token_ttl != ^access or c.refresh_token_ttl != ^refresh,
        select: c.id

    {_, ids} =
      Repo.update_all(query, set: [access_token_ttl: access, refresh_token_ttl: refresh])

    Enum.each(ids, &Clients.invalidate_cache/1)
  end

  defp within(key, min, max) do
    case get(key) do
      value when is_integer(value) and value >= min and value <= max ->
        :ok

      value ->
        {:error,
         "config :goodbase, GoodBase.Oauth, #{key}: must be a whole number of seconds " <>
           "between #{min} and #{max}, got: #{inspect(value)}. " <>
           "The upper limit is max_ttl in config :boruta, Boruta.Oauth."}
    end
  end

  defp get(key) do
    :goodbase
    |> Application.get_env(GoodBase.Oauth, [])
    |> Keyword.get(key, Keyword.fetch!(@defaults, key))
  end
end
