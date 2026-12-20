defmodule GoodBase.Oauth.Consent do
  @moduledoc """
  Remembered OAuth grants per user, client, and exact account resource.
  """

  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query

  alias GoodBase.Accounts.User
  alias GoodBase.Oauth
  alias GoodBase.Repo

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "oauth_consents" do
    field :client_id, :string
    field :resource, :string
    field :scopes, {:array, :string}, default: []
    field :identity_basis, :string, default: "preregistered"

    belongs_to :user, User

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @doc """
  True when this user already granted `client_id` a scope set that covers `scopes`
  for the exact `resource`.
  """
  @spec granted?(User.t(), String.t(), [String.t()], String.t()) :: boolean()
  def granted?(%User{id: user_id}, client_id, scopes, resource)
      when is_binary(client_id) and is_list(scopes) and is_binary(resource) do
    case get(user_id, client_id, resource) do
      %__MODULE__{scopes: granted} ->
        MapSet.subset?(MapSet.new(scopes), MapSet.new(granted))

      nil ->
        false
    end
  end

  @doc """
  Upserts a stored grant for `user` + `client_id` + `resource` with the given scopes.
  """
  @spec grant!(User.t(), String.t(), [String.t()], String.t(), atom() | String.t()) :: t()
  def grant!(%User{id: user_id}, client_id, scopes, resource, basis \\ "preregistered")
      when is_binary(client_id) and is_list(scopes) and is_binary(resource) do
    scopes =
      scopes
      |> Enum.filter(&(&1 in Oauth.scopes()))
      |> Enum.uniq()

    %__MODULE__{user_id: user_id}
    |> changeset(%{
      client_id: client_id,
      resource: resource,
      scopes: scopes,
      identity_basis: to_string(basis)
    })
    |> Repo.insert!(
      on_conflict: {:replace, [:scopes, :identity_basis, :updated_at]},
      conflict_target: [:user_id, :client_id, :resource]
    )
  end

  @doc "Returns the stored grant for this user, client, and resource, or nil."
  @spec get(Ecto.UUID.t(), String.t(), String.t()) :: t() | nil
  def get(user_id, client_id, resource)
      when is_binary(user_id) and is_binary(client_id) and is_binary(resource) do
    Repo.one(
      from c in __MODULE__,
        where: c.user_id == ^user_id and c.client_id == ^client_id and c.resource == ^resource
    )
  end

  @doc "Deletes remembered grants for a stored client identifier."
  @spec revoke_for_client(String.t()) :: non_neg_integer()
  def revoke_for_client(client_id) when is_binary(client_id) do
    {count, _} = Repo.delete_all(from c in __MODULE__, where: c.client_id == ^client_id)
    count
  end

  defp changeset(consent, attrs) do
    consent
    |> cast(attrs, [:client_id, :resource, :scopes, :identity_basis])
    |> validate_required([:user_id, :client_id, :resource, :scopes])
    |> unique_constraint([:user_id, :client_id, :resource])
  end
end
