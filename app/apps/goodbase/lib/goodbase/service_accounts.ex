defmodule GoodBase.ServiceAccounts do
  @moduledoc """
  Account-scoped workload identities. Only live human members can administer
  them.

  A service account works in two ways, each with its own list of permissions
  the installation offers:

    * internal executions (`GoodBase.Authorization.Execution`), limited to
      `safe_permissions/0`
    * its own credentials (`GoodBase.ServiceAccounts.Credentials`), limited to
      `external_permissions/0`

      config :goodbase, GoodBase.ServiceAccounts,
        safe_permissions: ["files:view"],
        external_permissions: ["files:view", "files:upload", "reports:view"]

  A member may assign any permission in either list that they hold themselves.
  """
  import Ecto.Query
  alias GoodBase.Accounts.{Scope, ServiceAccount}
  alias GoodBase.Accounts.ServiceAccount.{Event, Permission}
  alias GoodBase.{Audit, Authorization, Repo, StorableText}
  alias GoodBase.Authorization.Catalog
  alias GoodBase.ServiceAccounts.Credentials

  @type result :: {:ok, ServiceAccount.t()} | {:error, term()}
  @denied {:error, :unauthorized}

  @default_external ["files:view", "files:upload", "files:delete"]
  @upstream_external @default_external ++
                       ~w(files:manage crm:view crm:edit crm:delete crm:export
                          webhooks:view webhooks:manage webrtc:join webrtc:manage)
  # Never offered to a credential, whoever registers the feature.
  @never_external ~w(account members roles service_accounts spending plugins runtime agent)

  @doc "Lists up to 100 identities in UUID order, including tombstones."
  @spec list(Scope.t(), keyword()) ::
          {:ok, %{entries: [ServiceAccount.t()], next_cursor: Ecto.UUID.t() | nil}}
          | {:error, term()}
  def list(scope, opts \\ []) do
    with :ok <- manager(scope),
         true <- Keyword.keyword?(opts) and Keyword.keys(opts) -- [:limit, :after] == [] do
      page(scope, opts)
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  end

  defp page(scope, opts) do
    limit = Keyword.get(opts, :limit, 25)

    with true <- is_integer(limit) and limit in 1..100,
         {:ok, cursor} <- cursor(opts[:after]) do
      inspect_services(scope, fn resolved ->
        query =
          from s in ServiceAccount,
            where: s.account_id == ^scope.account.id,
            order_by: s.id,
            limit: ^(limit + 1)

        query = after_cursor(query, cursor)
        {page, rest} = Enum.split(Repo.all(query), limit)

        {:ok,
         %{
           entries: decorate(page, resolved.allowed_permissions),
           next_cursor: next_cursor(page, rest)
         }}
      end)
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp after_cursor(query, nil), do: query
  defp after_cursor(query, cursor), do: where(query, [s], s.id > ^cursor)
  defp next_cursor(_, []), do: nil
  defp next_cursor(page, _), do: List.last(page).id

  defp cursor(nil), do: {:ok, nil}
  defp cursor(id), do: cast_id(id)

  # Either letter case, but not the raw 16 bytes that `Ecto.UUID.cast/1` takes.
  defp cast_id(<<_::binary-size(36)>> = id), do: Ecto.UUID.cast(id)
  defp cast_id(_), do: :error

  @doc "Returns configured and effective permissions for one identity."
  @spec fetch(Scope.t(), Ecto.UUID.t()) :: result()
  def fetch(scope, id) do
    with :ok <- manager(scope) do
      inspect_services(scope, fn resolved ->
        lookup(scope.account.id, id, resolved.allowed_permissions)
      end)
    end
  end

  defp lookup(account_id, id, allowed) do
    with {:ok, id} <- cast_id(id),
         %ServiceAccount{} = service <-
           Repo.get_by(ServiceAccount, account_id: account_id, id: id) do
      {:ok, hd(decorate([service], allowed))}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Fills the permission fields of services in one account. `allowed` is the
  account's allowed permissions. The effective lists are empty unless the
  service is active.
  """
  @spec decorate([ServiceAccount.t()], MapSet.t(String.t())) :: [ServiceAccount.t()]
  def decorate([], _), do: []

  def decorate([first | _] = services, allowed) do
    ids = Enum.map(services, & &1.id)

    rows =
      Repo.all(
        from p in Permission,
          where: p.account_id == ^first.account_id and p.service_account_id in ^ids,
          order_by: p.name
      )

    assigned = Enum.group_by(rows, & &1.service_account_id, & &1.name)
    safe = MapSet.intersection(allowed, safe_permissions())
    external = MapSet.intersection(allowed, external_permissions())

    Enum.map(services, fn service ->
      names = Map.get(assigned, service.id, [])
      usable = if service.status == :active, do: names, else: []

      %{
        service
        | assigned_permissions: names,
          effective_permissions: Enum.filter(usable, &MapSet.member?(safe, &1)),
          external_effective_permissions: Enum.filter(usable, &MapSet.member?(external, &1))
      }
    end)
  end

  @doc "The permissions assigned to the service now that are also in `ceiling`."
  @spec permissions_within(ServiceAccount.t(), MapSet.t(String.t())) :: MapSet.t(String.t())
  def permissions_within(%ServiceAccount{id: id, account_id: account_id}, ceiling) do
    from(p in Permission,
      where: p.account_id == ^account_id and p.service_account_id == ^id,
      select: p.name
    )
    |> Repo.all()
    |> MapSet.new()
    |> MapSet.intersection(ceiling)
  end

  @doc "The configured scope loaders for service accounts."
  @spec loaders() :: [module()]
  def loaders, do: Keyword.get(Application.get_env(:goodbase, __MODULE__, []), :loaders, [])

  @doc "Runs the service scope loaders in order, accepting only changes to assigns."
  @spec apply_loaders(Scope.t()) :: Scope.t()
  def apply_loaders(scope) do
    Enum.reduce(loaders(), scope, fn mod, acc ->
      %Scope{assigns: assigns} = mod.load_scope(acc, :service_account)
      true = is_map(assigns)
      %{acc | assigns: assigns}
    end)
  end

  @doc "Catalogued product and narrow upstream permissions explicitly enabled for service use."
  @spec safe_permissions() :: MapSet.t(String.t())
  def safe_permissions do
    configured = Application.get_env(:goodbase, __MODULE__, [])[:safe_permissions] || []
    product = Application.get_env(:goodbase, Authorization, [])[:features] || []

    for {feature, permissions} <- Catalog.grouped(),
        p <- permissions,
        feature in product or p.name in ["files:view", "support:paid_reply", "search:paid_embed"],
        p.name in configured,
        not String.contains?(p.name, "*"),
        into: MapSet.new(),
        do: p.name
  end

  @doc """
  Catalogued permissions the installation offers to service account
  credentials. Set them with `external_permissions:`; the default is to view,
  upload and delete files. Eligible are file, CRM (except import), webhook and
  WebRTC streaming permissions, and those of product features.
  """
  @spec external_permissions() :: MapSet.t(String.t())
  def external_permissions do
    configured =
      Keyword.get(
        Application.get_env(:goodbase, __MODULE__, []),
        :external_permissions,
        @default_external
      )

    product = Application.get_env(:goodbase, Authorization, [])[:features] || []

    for {feature, permissions} <- Catalog.grouped(),
        p <- permissions,
        p.name in configured,
        p.name in @upstream_external or (feature in product and eligible_external?(p.name)),
        into: MapSet.new(),
        do: p.name
  end

  defp eligible_external?(name) do
    not String.contains?(name, "*") and hd(String.split(name, ":")) not in @never_external
  end

  @doc "Every permission that may be assigned to a service account."
  @spec delegable_permissions() :: MapSet.t(String.t())
  def delegable_permissions, do: MapSet.union(safe_permissions(), external_permissions())

  @doc "Raises `ArgumentError` when a configured permission is unknown or may not be offered."
  @spec validate_permissions!() :: :ok
  def validate_permissions! do
    config = Application.get_env(:goodbase, __MODULE__, [])

    if safe_permissions() != MapSet.new(Keyword.get(config, :safe_permissions, [])),
      do: raise(ArgumentError, "unsafe service permission")

    refused =
      Enum.uniq(Keyword.get(config, :external_permissions, [])) --
        MapSet.to_list(external_permissions())

    if refused != [],
      do:
        raise(
          ArgumentError,
          "external_permissions: #{inspect(refused)} cannot be offered to service accounts"
        )

    :ok
  end

  @doc "Creates an active identity without permissions or credentials."
  @spec create(Scope.t(), map()) :: result()
  def create(scope, attrs) do
    with :ok <- manager(scope), :ok <- fields(attrs, [:name, :purpose]) do
      change(scope, fn _ ->
        service = %ServiceAccount{
          account_id: scope.account.id,
          creator_id: scope.user.id,
          reason: "Created"
        }

        insert(scope, service, attrs)
      end)
    end
  end

  @doc """
  Replaces all direct permissions and invalidates execution bindings on change.

  Live credentials use the new permissions at once. When some were added while
  the service has such a credential, the event and the audit entry name them in
  `widened_permissions`.
  """
  @spec replace_permissions(Scope.t(), Ecto.UUID.t(), [String.t()], keyword()) :: result()
  def replace_permissions(scope, id, names, opts), do: edit(scope, id, :permissions, names, opts)
  @doc "Edits descriptive fields or the optional daily cap."
  @spec update(Scope.t(), Ecto.UUID.t(), map(), keyword()) :: result()
  def update(scope, id, attrs, opts), do: edit(scope, id, :updated, attrs, opts)

  @doc """
  Invalidates bindings, pauses API keys and revokes OAuth tokens. Assignments
  and credentials are retained for `resume/3`.
  """
  @spec suspend(Scope.t(), Ecto.UUID.t(), keyword()) :: result()
  def suspend(scope, id, opts), do: edit(scope, id, :suspended, nil, opts)

  @doc """
  Rechecks retained permissions before reactivation. Those that may no longer
  be assigned give `{:error, {:permissions_not_offered, names}}`: replace the
  permissions first.
  """
  @spec resume(Scope.t(), Ecto.UUID.t(), keyword()) :: result()
  def resume(scope, id, opts), do: edit(scope, id, :resumed, nil, opts)
  @doc "Permanently retires an identity and revokes all its credentials."
  @spec revoke(Scope.t(), Ecto.UUID.t(), keyword()) :: result()
  def revoke(scope, id, opts), do: edit(scope, id, :revoked, nil, opts)

  defp insert(scope, service, attrs) do
    with {:ok, created} <- Repo.insert(ServiceAccount.changeset(service, attrs)),
         do: record(scope, :created, service, created)
  end

  @doc """
  Runs `fun` with the caller's current permissions for a live human member who
  holds `service_accounts:view`.
  """
  @spec view(Scope.t(), (Authorization.resolved() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def view(scope, fun), do: with(:ok <- manager(scope), do: inspect_services(scope, fun))

  @doc """
  Like `view/2`, for changes: needs `service_accounts:manage` and holds the
  account's permission lock. Refuses to run inside another transaction.
  """
  @spec manage(Scope.t(), (Authorization.resolved() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def manage(scope, fun), do: with(:ok <- manager(scope), do: change(scope, fun))

  defp inspect_services(scope, fun) do
    Authorization.permission_transaction(scope, "service_accounts:view", same_member(scope, fun))
  end

  defp change(scope, fun) do
    if Repo.in_transaction?(),
      do: {:error, :nested_transaction},
      else:
        Authorization.change_permissions(
          scope,
          "service_accounts:manage",
          same_member(scope, fun)
        )
  end

  defp same_member(scope, fun) do
    fn resolved ->
      if resolved.account_user.id == scope.account_user.id, do: fun.(resolved), else: @denied
    end
  end

  defp manager(%Scope{impersonator: nil, admin_api_key: nil, execution: nil} = scope) do
    if match?({:membership, _}, Scope.principal(scope)), do: :ok, else: @denied
  end

  defp manager(_), do: @denied

  defp fields(attrs, keys) when is_map(attrs) do
    if Map.keys(attrs) -- keys == [], do: :ok, else: {:error, :invalid_fields}
  end

  defp fields(_, _), do: {:error, :invalid_fields}

  defp edit(scope, id, action, data, opts) do
    with :ok <- manager(scope), :ok <- options(opts) do
      change(scope, fn resolved ->
        edit_locked(scope, id, action, data, opts, resolved.allowed_permissions)
      end)
    end
  end

  defp edit_locked(scope, id, action, data, opts, allowed) do
    with {:ok, s} <- lookup(scope.account.id, id, allowed) do
      cond do
        action in [:suspended, :revoked] and s.status == action and s.reason == opts[:reason] and
            s.lock_version == opts[:lock_version] + 1 ->
          {:ok, s}

        s.lock_version != opts[:lock_version] ->
          {:error, :stale}

        s.status == :revoked ->
          {:error, :invalid_transition}

        true ->
          apply_edit(scope, s, action, data, opts[:reason], allowed)
      end
    end
  end

  defp options(opts) do
    if Keyword.keyword?(opts) and Enum.sort(Keyword.keys(opts)) == [:lock_version, :reason] and
         is_integer(opts[:lock_version]) and opts[:lock_version] > 0 and reason?(opts[:reason]),
       do: :ok,
       else: {:error, :invalid_options}
  end

  defp reason?(reason) do
    is_binary(reason) and StorableText.storable?(reason) and StorableText.fits?(reason, 200) and
      String.trim(reason) != ""
  end

  defp apply_edit(scope, s, action, data, reason, allowed) do
    with {:ok, changes, names} <- transition(scope, s, action, data) do
      if changes.changes == %{} and s.assigned_permissions == names do
        {:ok, s}
      else
        persist(scope, s, action, reason, allowed, changes, names)
      end
    end
  end

  defp persist(scope, s, action, reason, allowed, changes, names) do
    generation = if action == :updated, do: s.generation, else: s.generation + 1

    changes =
      Ecto.Changeset.change(changes,
        reason: reason,
        generation: generation,
        lock_version: s.lock_version + 1
      )

    with {:ok, updated} <- Repo.update(%{changes | filters: %{account_id: s.account_id}}) do
      if names != s.assigned_permissions, do: replace(s, names)
      widened = widened(s, action, names)
      sync_credentials(scope, updated, action)
      record(scope, action, s, hd(decorate([updated], allowed)), widened)
    end
  end

  defp widened(s, :permissions, names) do
    added = names -- s.assigned_permissions

    if added != [] and Credentials.active_credentials?(s.account_id, s.id),
      do: %{widened_permissions: added},
      else: %{}
  end

  defp widened(_, _, _), do: %{}

  defp sync_credentials(_, s, :suspended) do
    s.account_id
    |> Credentials.oauth_client_ids(s.id)
    |> Credentials.invalidate_oauth_tokens_for_clients()
  end

  defp sync_credentials(scope, s, :revoked) do
    {:ok, _} = Credentials.revoke_all_for_service(s.account_id, s.id, scope.user.id)
    :ok
  end

  defp sync_credentials(_, _, _), do: :ok

  defp transition(scope, s, :updated, attrs) do
    with :ok <- fields(attrs, [:name, :purpose, :daily_usd_cents]),
         :ok <- cap_access(scope, attrs) do
      case ServiceAccount.changeset(s, attrs) do
        %{valid?: false} = changes -> {:error, changes}
        changes -> {:ok, changes, s.assigned_permissions}
      end
    end
  end

  defp transition(scope, s, :permissions, names) when is_list(names) do
    with :ok <- delegate(scope, names),
         do: {:ok, Ecto.Changeset.change(s), Enum.sort(Enum.uniq(names))}
  end

  defp transition(scope, %{status: :suspended} = s, :resumed, _) do
    with :ok <- offered(scope, s.assigned_permissions),
         :ok <- delegate(scope, s.assigned_permissions),
         do: status(s, :active, s.assigned_permissions)
  end

  defp transition(_, %{status: :active} = s, :suspended, _),
    do: status(s, :suspended, s.assigned_permissions)

  defp transition(_, s, :revoked, _), do: status(s, :revoked, [])
  defp transition(_, _, _, _), do: {:error, :invalid_transition}

  defp status(s, status, names), do: {:ok, Ecto.Changeset.change(s, status: status), names}

  defp cap_access(scope, %{daily_usd_cents: _}) do
    if "spending:manage" in Catalog.names() and authorized?(scope, "spending:manage"),
      do: :ok,
      else: @denied
  end

  defp cap_access(_, _), do: :ok

  # Tells only someone who may delegate, for whom replacing them is the way out.
  defp offered(scope, names) do
    case Enum.reject(names, &MapSet.member?(delegable_permissions(), &1)) do
      [] ->
        :ok

      gone ->
        if authorized?(scope, "service_accounts:delegate"),
          do: {:error, {:permissions_not_offered, gone}},
          else: @denied
    end
  end

  defp delegate(scope, names) do
    if MapSet.subset?(MapSet.new(names), delegable_permissions()) and
         authorized?(scope, "service_accounts:delegate") and
         Enum.all?(names, &authorized?(scope, &1)), do: :ok, else: @denied
  end

  defp authorized?(scope, name), do: match?({:ok, _}, Authorization.authorize(scope, name))

  defp replace(s, names) do
    Repo.delete_all(
      from p in Permission, where: p.account_id == ^s.account_id and p.service_account_id == ^s.id
    )

    Repo.insert_all(
      Permission,
      Enum.map(names, &%{account_id: s.account_id, service_account_id: s.id, name: &1})
    )
  end

  defp record(scope, action, old, s, extra \\ %{}) do
    details = %{
      generation: s.generation,
      lock_version: s.lock_version,
      reason: s.reason,
      changed_fields:
        Enum.filter(
          [:name, :purpose, :status, :daily_usd_cents, :assigned_permissions],
          &(Map.fetch!(old, &1) != Map.fetch!(s, &1))
        ),
      before: snapshot(old),
      after: snapshot(s)
    }

    details = Map.merge(details, extra)

    event =
      Repo.insert!(%Event{
        account_id: s.account_id,
        service_account_id: s.id,
        actor_id: scope.user.id,
        action: to_string(action),
        details: details
      })

    :ok =
      Audit.log(scope, "service_account.#{action}", {"service_account", s.id},
        metadata: Map.put(details, :event_id, event.id)
      )

    {:ok, s}
  end

  defp snapshot(%{id: nil}), do: nil
  defp snapshot(s), do: Map.take(s, [:status, :assigned_permissions, :daily_usd_cents])
end
