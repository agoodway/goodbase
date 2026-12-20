defmodule GoodBase.Oauth.ResourceOwners do
  @moduledoc """
  Maps Boruta resource owners onto `phx.gen.auth` users.
  """

  @behaviour Boruta.Oauth.ResourceOwners

  alias Boruta.Oauth.ResourceOwner
  alias GoodBase.Accounts
  alias GoodBase.Accounts.User

  @impl true
  def get_by(username: username) do
    case Accounts.get_user_by_email(username) do
      %User{} = user -> {:ok, to_resource_owner(user)}
      _ -> {:error, "User not found."}
    end
  end

  def get_by(sub: sub) do
    case Accounts.get_user(sub) do
      %User{} = user -> {:ok, to_resource_owner(user)}
      _ -> {:error, "User not found."}
    end
  end

  @impl true
  def check_password(%ResourceOwner{sub: sub}, password) do
    case Accounts.get_user(sub) do
      %User{} = user ->
        if User.valid_password?(user, password) do
          :ok
        else
          {:error, "Invalid email or password."}
        end

      _ ->
        {:error, "Invalid email or password."}
    end
  end

  @impl true
  def authorized_scopes(%ResourceOwner{}), do: []

  @impl true
  def claims(%ResourceOwner{sub: sub}, _scope) do
    case Accounts.get_user(sub) do
      %User{} = user ->
        %{"email" => user.email}

      _ ->
        %{}
    end
  end

  @doc "Builds a Boruta resource owner from a user."
  @spec to_resource_owner(User.t()) :: ResourceOwner.t()
  def to_resource_owner(%User{} = user) do
    %ResourceOwner{
      sub: to_string(user.id),
      username: user.email,
      last_login_at: user.confirmed_at
    }
  end
end
