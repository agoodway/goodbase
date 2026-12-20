defmodule GoodBase.Oauth.TokenResource do
  @moduledoc """
  Local read/write of `oauth_tokens.resource` without modifying Boruta.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Boruta.Ecto.TokenStore
  alias Boruta.Oauth.Token, as: OauthToken
  alias GoodBase.Repo

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  schema "oauth_tokens" do
    field :type, :string
    field :sub, :string
    field :client_id, :binary_id
    field :value, :string
    field :refresh_token, :string
    field :resource, :string
    field :scope, :string
    field :api_grant_id, :binary_id
    field :api_grant_generation, :integer
    field :api_refresh_deadline, :integer
    field :expires_at, :integer
    field :inserted_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    field :refresh_token_revoked_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
  @typedoc "What the token cache is keyed by: type, value and refresh token."
  @type cached :: {String.t(), String.t(), String.t() | nil}

  @doc "Looks up a token or authorization-code row by its `value`."
  @spec get_by_value(term()) :: t() | nil
  def get_by_value(value) when is_binary(value) do
    Repo.get_by(__MODULE__, value: value)
  end

  def get_by_value(_), do: nil

  @doc "Looks up a token row by refresh token."
  @spec get_by_refresh_token(term()) :: t() | nil
  def get_by_refresh_token(token) when is_binary(token) do
    Repo.get_by(__MODULE__, refresh_token: token)
  end

  def get_by_refresh_token(_), do: nil

  @doc "True when the code/token value is stamped with exactly `resource`."
  @spec matches_value?(term(), String.t()) :: boolean()
  def matches_value?(value, resource) when is_binary(resource) do
    match?(%__MODULE__{resource: ^resource}, get_by_value(value))
  end

  def matches_value?(_, _), do: false

  @doc "Stamps `resource` on the row whose `value` is `value`."
  @spec stamp_value(String.t(), String.t()) :: :ok | :error
  def stamp_value(value, resource) when is_binary(value) and is_binary(resource) do
    query =
      from t in __MODULE__,
        where: t.value == ^value and (is_nil(t.resource) or t.resource == ^resource)

    case Repo.update_all(query, set: [resource: resource]) do
      {count, _} when count > 0 -> :ok
      _ -> :error
    end
  end

  def stamp_value(_, _), do: :error

  @doc "Deletes credential rows whose `value` is `value`."
  @spec delete_by_value(String.t()) :: :ok
  def delete_by_value(value) when is_binary(value) do
    query =
      from t in __MODULE__,
        where: t.value == ^value,
        select: {t.type, t.value, t.refresh_token}

    {_count, rows} = Repo.delete_all(query)
    invalidate_rows(rows)
    :ok
  end

  def delete_by_value(_), do: :ok

  @doc "Deletes all OAuth credentials for one user and exact resource, including unused codes."
  @spec delete_for_subject(String.t(), String.t()) :: non_neg_integer()
  def delete_for_subject(subject, resource) do
    query =
      from t in __MODULE__,
        where: t.sub == ^subject and t.resource == ^resource,
        select: {t.type, t.value, t.refresh_token}

    {count, rows} = Repo.delete_all(query)
    invalidate_rows(rows)
    count
  end

  @doc "Revokes one client's live credentials. See `revoke_for_clients/1`."
  @spec revoke_for_client(Ecto.UUID.t()) :: [cached()]
  def revoke_for_client(client_id), do: revoke_for_clients([client_id])

  @doc """
  Revokes the live tokens and codes of these clients. Returns their cache keys:
  pass them to `invalidate_rows/1` after the transaction commits.
  """
  @spec revoke_for_clients([Ecto.UUID.t()]) :: [cached()]
  def revoke_for_clients([]), do: []

  def revoke_for_clients(client_ids) do
    now = DateTime.utc_now()

    query =
      from t in __MODULE__,
        where: t.client_id in ^client_ids,
        where:
          is_nil(t.revoked_at) or
            (not is_nil(t.refresh_token) and is_nil(t.refresh_token_revoked_at)),
        update: [
          set: [
            revoked_at: coalesce(t.revoked_at, ^now),
            refresh_token_revoked_at: coalesce(t.refresh_token_revoked_at, ^now)
          ]
        ],
        select: {t.type, t.value, t.refresh_token}

    {_count, rows} = Repo.update_all(query, [])
    rows
  end

  @doc """
  Revokes one client's live token or code by its `value`, and leaves another
  client's alone. Returns cache keys, as `revoke_for_clients/1`.
  """
  @spec revoke_value(String.t(), Ecto.UUID.t()) :: [cached()]
  def revoke_value(value, client_id) when is_binary(value) do
    query =
      from t in __MODULE__,
        where: t.value == ^value and t.client_id == ^client_id and is_nil(t.revoked_at),
        select: {t.type, t.value, t.refresh_token}

    {_count, rows} = Repo.update_all(query, set: [revoked_at: DateTime.utc_now()])
    rows
  end

  @doc "Deletes every credential of these clients. Returns their cache keys, as `revoke_for_clients/1`."
  @spec delete_for_clients([Ecto.UUID.t()]) :: [cached()]
  def delete_for_clients(client_ids) do
    query =
      from t in __MODULE__,
        where: t.client_id in ^client_ids,
        select: {t.type, t.value, t.refresh_token}

    {_count, rows} = Repo.delete_all(query)
    rows
  end

  @doc """
  Deletes one client's access tokens that expired more than a minute ago. Rows
  with a refresh token stay, since that outlives the access token.
  """
  @spec delete_expired(Ecto.UUID.t()) :: :ok
  def delete_expired(client_id) do
    cutoff = System.system_time(:second) - 60

    Repo.delete_all(
      from t in __MODULE__,
        where: t.client_id == ^client_id and t.type == "access_token",
        where: is_nil(t.refresh_token) and t.expires_at < ^cutoff
    )

    :ok
  end

  @doc "Drops cached copies of these credentials."
  @spec invalidate_rows([cached()]) :: :ok
  def invalidate_rows(rows) do
    Enum.each(rows, fn {type, value, refresh_token} ->
      TokenStore.invalidate(%OauthToken{
        type: type || "",
        scope: "",
        value: value,
        refresh_token: refresh_token
      })
    end)
  end

  @doc "Locks the unrevoked refresh row so concurrent replay cannot mint two successors."
  @spec claim_unrevoked_refresh(term()) :: :ok | :error
  def claim_unrevoked_refresh(token) when is_binary(token) and token != "" do
    query =
      from t in "oauth_tokens",
        where:
          t.refresh_token == ^token and is_nil(t.revoked_at) and
            is_nil(t.refresh_token_revoked_at),
        lock: "FOR UPDATE",
        select: t.id

    case Repo.one(query) do
      id when not is_nil(id) -> :ok
      nil -> :error
    end
  end

  def claim_unrevoked_refresh(_), do: :error

  @doc """
  True when `(user_id, client_id)` holds at least one live (unrevoked, unexpired)
  access token or unrevoked, unexpired refresh token bound to `resource`.
  """
  @spec active_grant?(String.t(), String.t(), String.t()) :: boolean()
  def active_grant?(user_id, client_id, resource)
      when is_binary(user_id) and is_binary(client_id) and is_binary(resource) do
    case Ecto.UUID.cast(client_id) do
      {:ok, uuid} -> Repo.exists?(active_grant_query(user_id, uuid, resource))
      :error -> false
    end
  end

  def active_grant?(_, _, _), do: false

  defp active_grant_query(user_id, client_uuid, resource) do
    now = System.system_time(:second)

    from t in "oauth_tokens",
      join: c in "oauth_clients",
      on: c.id == t.client_id,
      where: t.type == "access_token" and t.sub == ^user_id,
      where: t.client_id == type(^client_uuid, :binary_id) and t.resource == ^resource,
      where: is_nil(t.revoked_at),
      where:
        t.expires_at > ^now or
          (not is_nil(t.refresh_token) and is_nil(t.refresh_token_revoked_at) and
             fragment(
               "FLOOR(EXTRACT(EPOCH FROM (? AT TIME ZONE 'UTC'))) + ? > ?",
               t.inserted_at,
               c.refresh_token_ttl,
               ^now
             ))
  end
end
