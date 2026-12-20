defmodule GoodBase.Authorization.Execution do
  @moduledoc """
  Trusted execution resolvers validate the persisted run, grant and target on every
  lookup. They must return immutable binding fields and explicitly approve each
  resource, including nil for account-wide operations.
  """
  alias GoodBase.Accounts.{Account, AccountUser, Scope, ServiceAccount, User}
  alias GoodBase.Authorization
  alias GoodBase.Authorization.{Catalog, Policy}
  alias GoodBase.Repo
  alias GoodBase.ServiceAccounts

  @callback resolve_execution(String.t()) :: {:ok, map()} | {:error, term()}
  @callback authorize_resource(Scope.t(), String.t(), term(), map()) :: :ok | {:error, term()}
  @denied {:error, :unauthorized}

  defp config, do: Application.get_env(:goodbase, ServiceAccounts, [])
  defp resolvers, do: Keyword.get(config(), :resolvers, [])

  @doc "Validates the service allowlists and registered callbacks at startup."
  def validate! do
    ServiceAccounts.validate_permissions!()

    for {_, mod} <- resolvers() do
      ensure_callback!(mod, :resolve_execution, 1)
      ensure_callback!(mod, :authorize_resource, 4)
    end

    for mod <- ServiceAccounts.loaders(), do: ensure_callback!(mod, :load_scope, 2)
    :ok
  end

  defp ensure_callback!(mod, name, arity) do
    unless Code.ensure_loaded?(mod) and function_exported?(mod, name, arity),
      do: raise(ArgumentError, "missing execution callback #{inspect(mod)}.#{name}/#{arity}")
  end

  @doc "Resolves an opaque execution reference against its exact principal and account."
  def load(account_id, principal, {key, ref})
      when is_atom(key) and is_binary(ref) and ref != "" do
    with {:ok, ^account_id} <- Ecto.UUID.cast(account_id),
         mod when is_atom(mod) and not is_nil(mod) <- Keyword.get(resolvers(), key),
         {:ok, %{account_id: ^account_id, principal: ^principal, ceiling: names} = grant} <-
           mod.resolve_execution(ref),
         true <- valid_grant?(grant),
         %Account{} = account <- Repo.get_by(Account, id: account_id, status: :active),
         {:ok, scope} <- hydrate(account, principal, grant) do
      effective = MapSet.intersection(scope.permissions, MapSet.new(names))
      execution = %{key: key, ref: ref, resolver: mod, grant: grant}

      {:ok,
       %{
         scope
         | execution: execution,
           permissions: effective,
           owner?: false,
           granted_permissions: effective
       }}
    else
      {:error, :unavailable} = error -> error
      _ -> @denied
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def load(_, _, _), do: @denied

  defp valid_grant?(
         %{
           grant_id: id,
           generation: gen,
           ceiling: [_ | _] = names,
           purpose: purpose,
           constraints: constraints
         } = grant
       )
       when is_binary(id) and id != "" and is_integer(gen) and gen > 0 and is_map(constraints) and
              is_binary(purpose) and is_list(names) do
    String.trim(purpose) != "" and MapSet.subset?(MapSet.new(names), Catalog.names()) and
      current?(grant)
  end

  defp valid_grant?(_), do: false

  defp current?(%{status: status}) when status != :active, do: false

  defp current?(%{expires_at: %DateTime{} = expiry}),
    do: DateTime.after?(expiry, DateTime.utc_now())

  defp current?(grant), do: is_nil(grant[:expires_at])

  defp hydrate(account, {:service_account, id, generation}, grant) do
    allowed = Authorization.allowed_permissions(account.id)

    with true <-
           Enum.uniq(Map.get(grant, :required_loaders, [])) -- ServiceAccounts.loaders() == [],
         {:ok, ^id} <- Ecto.UUID.cast(id),
         %ServiceAccount{} = service <-
           Repo.get_by(ServiceAccount,
             account_id: account.id,
             id: id,
             status: :active,
             generation: generation
           ) do
      permissions =
        ServiceAccounts.permissions_within(
          service,
          MapSet.intersection(allowed, ServiceAccounts.safe_permissions())
        )

      scope = %Scope{
        account: account,
        service_account: service,
        allowed_permissions: allowed,
        permissions: permissions
      }

      {:ok, ServiceAccounts.apply_loaders(scope)}
    else
      _ -> @denied
    end
  end

  defp hydrate(account, {:membership, id}, %{user_id: user_id}) do
    with %AccountUser{} <-
           Repo.get_by(AccountUser,
             id: id,
             account_id: account.id,
             user_id: user_id
           ),
         %User{} = user <- Repo.get(User, user_id),
         {:ok, %Scope{account_user: %{id: ^id}} = scope} <-
           Authorization.load_scope(Scope.for_user(user), account) do
      {:ok, scope}
    else
      _ -> @denied
    end
  end

  defp hydrate(_, _, _), do: @denied

  @doc "Reloads the binding and checks current resource authority."
  def authorize(
        %Scope{
          execution: %{key: key, ref: ref, resolver: mod, grant: grant} = binding,
          account: %Account{id: account_id},
          service_credential: nil,
          admin_api_key: nil,
          impersonator: nil
        } = scope,
        name,
        resource
      ) do
    with {:ok, %Scope{execution: ^binding} = live} <-
           load(account_id, Scope.principal(scope), {key, ref}),
         true <- MapSet.member?(live.permissions, name),
         true <- same_account?(resource, account_id),
         :ok <- mod.authorize_resource(live, name, resource, grant.constraints),
         :ok <- Policy.check(live, name, resource) do
      {:ok,
       Map.take(live, [
         :account_user,
         :owner?,
         :permissions,
         :granted_permissions,
         :allowed_permissions
       ])}
    else
      {:error, :unavailable} = error -> error
      _ -> @denied
    end
  rescue
    _ -> @denied
  end

  def authorize(_, _, _), do: @denied

  @doc "Whether a resource that names its account names this one."
  @spec same_account?(term(), Ecto.UUID.t()) :: boolean()
  def same_account?(%{account_id: id}, account_id), do: id == account_id
  def same_account?(%{"account_id" => id}, account_id), do: id == account_id
  def same_account?(_, _), do: true
end
