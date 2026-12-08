defmodule GoodBase.Oauth.TokenResource do
  @moduledoc """
  Local read/write of `oauth_tokens.resource` without modifying Boruta.
  """

  use Ecto.Schema

  import Ecto.Query

  alias GoodBase.Repo

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  schema "oauth_tokens" do
    field :type, :string
    field :value, :string
    field :refresh_token, :string
    field :resource, :string
  end

  @type t :: %__MODULE__{}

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

  @doc "True when the refresh token is stamped with exactly `resource`."
  @spec matches_refresh?(term(), String.t()) :: boolean()
  def matches_refresh?(token, resource) when is_binary(resource) do
    match?(%__MODULE__{resource: ^resource}, get_by_refresh_token(token))
  end

  def matches_refresh?(_, _), do: false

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
    from(t in __MODULE__, where: t.value == ^value) |> Repo.delete_all()
    :ok
  end

  def delete_by_value(_), do: :ok

  @doc "Locks the unrevoked refresh row so concurrent replay cannot mint two successors."
  @spec claim_unrevoked_refresh(term()) :: :ok | :error
  def claim_unrevoked_refresh(token) when is_binary(token) and token != "" do
    query =
      from t in "oauth_tokens",
        where: t.refresh_token == ^token and is_nil(t.refresh_token_revoked_at),
        lock: "FOR UPDATE",
        select: t.id

    case Repo.one(query) do
      id when not is_nil(id) -> :ok
      nil -> :error
    end
  end

  def claim_unrevoked_refresh(_), do: :error
end
