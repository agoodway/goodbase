defmodule GoodBase.Webhooks.Inbound do
  @moduledoc """
  Context for inbound webhook receiver endpoints, event persistence, and
  processing.

  Supports two strictly isolated ownership scopes:

    * **Installation-wide** (`list_handlers/1`, `list_endpoints/1`,
      `create_endpoint/2`, etc.): manages records with `account_id: nil` and
      requires `scope.user.superadmin == true` (verified against the database
      inside every write transaction).
    * **Account-scoped** (`list_account_handlers/1`, `list_account_endpoints/1`,
      `create_account_endpoint/2`, etc.): manages records belonging to
      `scope.account.id`, requires `inbound_webhooks:view` for reads and
      `Authorization.permission_transaction/3` with `inbound_webhooks:manage`
      for writes, and never falls back to installation-wide records.

  In both scopes, impersonating callers are refused endpoint creation, verifier
  changes, secret reveal, and secret rotation. Every write logs to
  `GoodBase.Audit.log/4` inside its transaction without recording secret values.
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Account, Scope, ServiceAccount, User}
  alias GoodBase.{Audit, Authorization, Repo, ServiceAccounts}
  alias GoodBase.Authorization.Policy
  alias GoodBase.Plugins.Store

  alias GoodBase.Webhooks.Inbound.{
    Action,
    Attempt,
    Authority,
    Catalog,
    Endpoint,
    Event,
    Grant,
    Handler,
    ProcessJob
  }

  @always_stripped_headers [
    "authorization",
    "cookie",
    "proxy-authorization",
    "x-api-key",
    "webhook-signature"
  ]

  @default_overlap_hours 24
  @max_overlap_hours 168

  ## Ingestion (public plug)

  @doc "Fetches an inbound endpoint by its opaque public URL `token`, or `nil`."
  @spec get_endpoint_by_token(String.t()) :: Endpoint.t() | nil
  def get_endpoint_by_token(token) when is_binary(token) do
    Repo.get_by(Endpoint, token: token)
  end

  @doc """
  Records a verified inbound event in Postgres and enqueues `ProcessJob` in
  the same transaction.

  When `attrs[:external_id]` is non-nil and already exists for `endpoint`,
  returns `{:ok, :duplicate}` without inserting a row or enqueueing a job.
  """
  @spec record_event(Endpoint.t(), map()) ::
          {:ok, Event.t() | :duplicate} | {:error, :endpoint_changed | :unavailable}
  def record_event(%Endpoint{} = endpoint, attrs) when is_map(attrs) do
    now = Map.get(attrs, :received_at, DateTime.utc_now())

    Repo.transaction(fn ->
      with {:ok, endpoint} <- lock_unchanged(endpoint) do
        accept_event(endpoint, attrs, now)
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc "Rechecks a challenge against the verified receiver before responding."
  def confirm_challenge(endpoint) do
    Repo.transaction(fn ->
      case lock_unchanged(endpoint) do
        {:ok, _} -> :ok
        error -> error
      end
    end)
  end

  @verification_fields [
    :handler,
    :account_id,
    :current_grant_id,
    :auth_type,
    :auth_config,
    :secret,
    :previous_secret,
    :previous_secret_expires_at,
    :token
  ]

  defp lock_unchanged(%Endpoint{} = verified) do
    with :ok <- Authority.check(verified),
         :ok <- lock_account_for_intake(verified.account_id),
         %Endpoint{enabled: true} = current <-
           Repo.one(from e in Endpoint, where: e.id == ^verified.id, lock: "FOR NO KEY UPDATE"),
         true <- Authority.owner(current) == Authority.owner(verified),
         true <-
           Map.take(current, @verification_fields) == Map.take(verified, @verification_fields),
         true <-
           Endpoint.active_secrets(current) ==
             Endpoint.active_secrets(
               verified,
               verified.verification_started_at || DateTime.utc_now()
             ),
         :ok <- check_intake_grant(current) do
      {:ok, %{current | plugin_generation: verified.plugin_generation}}
    else
      _ -> {:error, :endpoint_changed}
    end
  end

  defp lock_account_for_intake(nil), do: :ok

  defp lock_account_for_intake(account_id) do
    case Repo.one(
           from a in Account, where: a.id == ^account_id, select: a.id, lock: "FOR KEY SHARE"
         ) do
      nil -> {:error, :endpoint_changed}
      _id -> :ok
    end
  end

  defp accept_event(endpoint, attrs, now) do
    case insert_event(endpoint, attrs, now) do
      {:inserted, event} ->
        Repo.update_all(
          from(e in Endpoint, where: e.id == ^endpoint.id),
          set: [last_received_at: now, updated_at: now]
        )

        case PgFlow.enqueue(ProcessJob, %{"ids" => [event.id]}) do
          {:ok, _} -> event
          {:error, _} -> Repo.rollback(:unavailable)
        end

      :duplicate ->
        :duplicate
    end
  end

  @doc "Enqueues `ProcessJob` with `input`. Raises if `PgFlow.enqueue/2` fails."
  @spec enqueue!(map()) :: term()
  def enqueue!(input) when is_map(input) do
    case PgFlow.enqueue(ProcessJob, input) do
      {:ok, run_id} -> run_id
      {:error, reason} -> raise "failed to enqueue inbound webhook job: #{inspect(reason)}"
    end
  end

  ## Public URL helper

  @doc "Returns the full public receiver URL for `endpoint`."
  @spec endpoint_url(Endpoint.t()) :: String.t()
  def endpoint_url(%Endpoint{token: token}) do
    GoodBaseWeb.Endpoint.url() <> "/webhooks/in/" <> token
  end

  ## Handlers

  @doc "Lists inbound handlers eligible for installation-wide endpoints (superadmin only)."
  @spec list_handlers(Scope.t()) :: {:ok, [map()]} | {:error, :unauthorized}
  def list_handlers(scope) do
    with :ok <- require_superadmin(scope) do
      {:ok, available_handlers(nil)}
    end
  end

  @doc "Lists inbound handlers eligible for account-scoped endpoints (`inbound_webhooks:view`)."
  @spec list_account_handlers(Scope.t()) :: {:ok, [map()]} | {:error, :unauthorized}
  def list_account_handlers(scope) do
    with :ok <- can_view_account(scope) do
      {:ok, available_handlers(scope.account.id)}
    end
  end

  @doc "Reports availability without disclosing configuration or generation."
  defdelegate availability(row), to: Authority

  @doc "Returns display availability by ID for a list of endpoints or events."
  defdelegate availability_by_id(rows), to: Authority

  @doc "Returns account-visible disable impact to the plugin manager."
  def impact(scope, plugin_id) do
    if can_view_account(scope) == :ok do
      endpoints =
        from e in Endpoint, where: e.account_id == ^scope.account.id and e.plugin_id == ^plugin_id

      events =
        from e in Event,
          where:
            e.account_id == ^scope.account.id and e.plugin_id == ^plugin_id and
              e.status == :pending

      %{
        endpoints: Repo.aggregate(endpoints, :count),
        pending_events: Repo.aggregate(events, :count)
      }
    else
      %{}
    end
  end

  defp available_handlers(account) do
    for {descriptor, fields} <- Authority.available(account),
        do: Map.merge(format_handler(descriptor), fields)
  end

  defp format_handler(%{module: mod} = descriptor) do
    {:ok, normalized} = Catalog.verifier(descriptor)

    {verifier_mode, auth_type, auth_config} =
      case normalized do
        :configurable -> {:configurable, nil, %{}}
        {type, config} -> {:pinned, type, config}
      end

    %{
      key: descriptor.key,
      name: mod.name(),
      description: mod.description(),
      scope: descriptor.scope,
      verifier_mode: verifier_mode,
      auth_type: auth_type,
      auth_config: auth_config,
      action: Action.action?(mod),
      permissions: if(Action.action?(mod), do: Action.permissions(mod), else: [])
    }
  end

  ## Endpoints (installation-wide, superadmin only)

  @doc "Lists all installation-wide inbound endpoints, newest first."
  @spec list_endpoints(Scope.t()) :: {:ok, [Endpoint.t()]} | {:error, :unauthorized}
  def list_endpoints(scope) do
    with :ok <- require_superadmin(scope) do
      {:ok, do_list_endpoints(:installation)}
    end
  end

  @doc "Fetches one installation-wide inbound endpoint."
  @spec get_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def get_endpoint(scope, id) do
    with :ok <- require_superadmin(scope), do: fetch_endpoint(:installation, id)
  end

  @doc "Changeset for an endpoint form."
  @spec change_endpoint(Endpoint.t(), map()) :: Ecto.Changeset.t()
  def change_endpoint(%Endpoint{id: nil} = endpoint, attrs),
    do: Endpoint.create_changeset(endpoint, attrs)

  def change_endpoint(%Endpoint{} = endpoint, attrs),
    do: Endpoint.update_changeset(endpoint, attrs)

  @doc """
  Creates an installation-wide inbound endpoint with a generated opaque
  `whin_...` token. If `attrs` contains a non-blank `"secret"` / `:secret`,
  it is validated and encrypted; otherwise a fresh secret matching the
  endpoint's verifier is generated.

  Refused while impersonating. The returned struct carries the plaintext
  secret so the caller can show it once.
  """
  @spec create_endpoint(Scope.t(), map()) ::
          {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def create_endpoint(scope, attrs) when is_map(attrs) do
    superadmin_transaction(scope, [refuse_impersonation: true], fn ->
      do_create_endpoint(scope, :installation, attrs)
    end)
  end

  @doc """
  Updates `name`, `description`, `enabled`, and (for `:configurable` handlers)
  `auth_type` and `auth_config`. Refuses auth changes while impersonating.
  """
  @spec update_endpoint(Scope.t(), term(), map()) ::
          {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | :unauthorized | :not_found}
  def update_endpoint(scope, id, attrs) when is_map(attrs) do
    superadmin_transaction(scope, [], fn ->
      do_update_endpoint(scope, :installation, id, attrs)
    end)
  end

  @doc "Enables an installation-wide inbound endpoint."
  @spec enable_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def enable_endpoint(scope, id) do
    superadmin_transaction(scope, [], fn ->
      with {:ok, endpoint} <- fetch_endpoint(:installation, id, lock: true),
           do: do_set_enabled(scope, endpoint, true)
    end)
  end

  @doc "Disables an installation-wide inbound endpoint."
  @spec disable_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def disable_endpoint(scope, id) do
    superadmin_transaction(scope, [], fn ->
      with {:ok, endpoint} <- fetch_endpoint(:installation, id, lock: true),
           do: do_set_enabled(scope, endpoint, false)
    end)
  end

  @doc "Deletes an installation-wide inbound endpoint with its events and attempts."
  @spec delete_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def delete_endpoint(scope, id) do
    superadmin_transaction(scope, [], fn ->
      do_delete_endpoint(scope, :installation, id)
    end)
  end

  ## Endpoints (account-scoped)

  @doc "Lists the account's inbound endpoints, newest first (`inbound_webhooks:view`)."
  @spec list_account_endpoints(Scope.t()) :: {:ok, [Endpoint.t()]} | {:error, :unauthorized}
  def list_account_endpoints(scope) do
    with :ok <- can_view_account(scope) do
      {:ok, do_list_endpoints({:account, scope.account.id})}
    end
  end

  @doc "Fetches one of the account's inbound endpoints (`inbound_webhooks:view`)."
  @spec get_account_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def get_account_endpoint(scope, id) do
    with :ok <- can_view_account(scope), do: fetch_endpoint({:account, scope.account.id}, id)
  end

  @doc """
  Creates an account-scoped inbound endpoint owned by `scope.account`
  (`inbound_webhooks:manage`). Refused while impersonating. The returned
  struct carries the plaintext secret once.
  """
  @spec create_account_endpoint(Scope.t(), map()) ::
          {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | atom()}
  def create_account_endpoint(scope, attrs) when is_map(attrs) do
    attrs = stringify_keys(attrs)
    owner = {:account, account_id(scope)}

    if account_action(attrs["handler"]) do
      binding_transaction(scope, &create_bound_endpoint(scope, &1, owner, attrs))
    else
      account_manage_transaction(scope, [refuse_impersonation: true], fn ->
        do_create_endpoint(scope, owner, attrs)
      end)
    end
  end

  ## Action grants (account-scoped)

  @doc """
  Binds an account action endpoint to `service_account_id` with a fresh grant
  and makes it the endpoint's current grant. Earlier grants stay valid for the
  events accepted under them. Does not enable the endpoint.

  Requires a live, non-impersonating member holding `inbound_webhooks:manage`,
  `service_accounts:view`, `service_accounts:delegate` and every permission the
  action declares; the active service account must hold each of them too.
  """
  @spec bind_account_endpoint(Scope.t(), term(), term()) ::
          {:ok, Grant.t()} | {:error, atom()}
  def bind_account_endpoint(scope, endpoint_id, service_account_id) do
    binding_transaction(scope, fn resolved ->
      with {:ok, endpoint} <-
             fetch_endpoint({:account, scope.account.id}, endpoint_id, lock: true),
           true <- account_action(endpoint.handler) != nil || {:error, :not_an_action},
           :ok <- Authority.eligible(endpoint) do
        bind(scope, resolved, endpoint, service_account_id)
      end
    end)
  end

  @doc """
  Lists an account endpoint's grants, newest first. Grants name service
  accounts, so this needs `service_accounts:view` besides `inbound_webhooks:view`.
  """
  @spec list_account_grants(Scope.t(), term()) ::
          {:ok, [Grant.t()]} | {:error, :unauthorized | :not_found}
  def list_account_grants(scope, endpoint_id) do
    with :ok <- can_view_account(scope),
         {:ok, _} <- Authorization.authorize(scope, "service_accounts:view"),
         {:ok, endpoint} <- fetch_endpoint({:account, scope.account.id}, endpoint_id) do
      {:ok,
       Repo.all(
         from g in Grant,
           where: g.endpoint_id == ^endpoint.id,
           order_by: [desc: g.inserted_at, desc: g.id],
           preload: [:service_account]
       )}
    end
  end

  @doc """
  Lists the account's service accounts that `handler_key`'s action can run
  as: active ones whose effective permissions cover the action's. The same
  rule decides binding, which re-checks it, so a listed identity can still be
  refused if it changes in between. Needs `service_accounts:view`.
  """
  @spec list_account_grant_candidates(Scope.t(), String.t()) ::
          {:ok, [ServiceAccount.t()]} | {:error, :unauthorized | :not_an_action}
  def list_account_grant_candidates(scope, handler_key) do
    with mod when is_atom(mod) <- account_action(handler_key) || {:error, :not_an_action},
         :ok <- can_view_account(scope),
         {:ok, services} <- all_service_accounts(scope, nil, []) do
      needed = Action.permissions(mod)

      {:ok,
       Enum.filter(services, &(&1.status == :active and needed -- &1.effective_permissions == []))}
    end
  end

  defp all_service_accounts(scope, cursor, acc) do
    case ServiceAccounts.list(scope, limit: 100, after: cursor) do
      {:ok, %{entries: entries, next_cursor: nil}} ->
        {:ok, acc ++ entries}

      {:ok, %{entries: entries, next_cursor: next}} ->
        all_service_accounts(scope, next, acc ++ entries)

      {:error, _} ->
        {:error, :unauthorized}
    end
  end

  @doc """
  Permanently revokes one grant of an account endpoint. Requires
  `inbound_webhooks:manage` and `service_accounts:delegate` from a live,
  non-impersonating member, but not the action's permissions. Revoking the
  current grant disables the endpoint until a fresh binding and an explicit
  enable. Revoking an already revoked grant changes nothing.
  """
  @spec revoke_account_grant(Scope.t(), term(), term(), String.t()) ::
          {:ok, Grant.t()} | {:error, atom()}
  def revoke_account_grant(scope, endpoint_id, grant_id, reason) do
    reason = if is_binary(reason), do: String.trim(reason), else: ""

    if reason == "" or String.length(reason) > 500 do
      {:error, :invalid_reason}
    else
      binding_transaction(scope, &revoke_locked(scope, &1, endpoint_id, grant_id, reason))
    end
  end

  defp create_bound_endpoint(scope, resolved, owner, attrs) do
    with {:ok, endpoint} <- do_create_endpoint(scope, owner, attrs),
         {:ok, grant} <- bind(scope, resolved, endpoint, attrs["service_account_id"]) do
      {:ok, %{endpoint | current_grant_id: grant.id}}
    end
  end

  defp revoke_locked(scope, resolved, endpoint_id, grant_id, reason) do
    with :ok <- holds(scope, resolved, ["service_accounts:delegate"]),
         {:ok, endpoint} <- fetch_endpoint({:account, scope.account.id}, endpoint_id, lock: true),
         {:ok, grant} <- fetch_grant(endpoint, grant_id) do
      revoke(scope, endpoint, grant, reason)
    end
  end

  @doc """
  Updates one of the account's inbound endpoints (`inbound_webhooks:manage`).
  Refuses verifier changes while impersonating.
  """
  @spec update_account_endpoint(Scope.t(), term(), map()) ::
          {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | :unauthorized | :not_found}
  def update_account_endpoint(scope, id, attrs) when is_map(attrs) do
    account_manage_transaction(scope, [], fn ->
      do_update_endpoint(scope, {:account, scope.account.id}, id, attrs)
    end)
  end

  @doc "Enables one of the account's inbound endpoints (`inbound_webhooks:manage`)."
  @spec enable_account_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def enable_account_endpoint(scope, id) do
    account_manage_transaction(scope, [], fn ->
      with {:ok, endpoint} <- fetch_endpoint({:account, scope.account.id}, id, lock: true),
           do: do_set_enabled(scope, endpoint, true)
    end)
  end

  @doc "Disables one of the account's inbound endpoints (`inbound_webhooks:manage`)."
  @spec disable_account_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def disable_account_endpoint(scope, id) do
    account_manage_transaction(scope, [], fn ->
      with {:ok, endpoint} <- fetch_endpoint({:account, scope.account.id}, id, lock: true),
           do: do_set_enabled(scope, endpoint, false)
    end)
  end

  @doc "Deletes one of the account's inbound endpoints (`inbound_webhooks:manage`)."
  @spec delete_account_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def delete_account_endpoint(scope, id) do
    account_manage_transaction(scope, [], fn ->
      do_delete_endpoint(scope, {:account, scope.account.id}, id)
    end)
  end

  ## Secrets

  @doc """
  Reveals an installation-wide endpoint's current secret plus its previous
  secret and expiry while still active. Refused while impersonating.
  """
  @spec reveal_secret(Scope.t(), term()) ::
          {:ok,
           %{
             secret: String.t(),
             previous_secret: String.t() | nil,
             previous_secret_expires_at: DateTime.t() | nil
           }}
          | {:error, :unauthorized | :not_found}
  def reveal_secret(scope, id) do
    superadmin_transaction(scope, [refuse_impersonation: true], fn ->
      do_reveal_secret(scope, nil, :installation, id)
    end)
  end

  @doc """
  Reveals an account endpoint's current secret plus its previous secret and
  expiry while still active (`inbound_webhooks:manage`). Refused while
  impersonating.
  """
  @spec reveal_account_secret(Scope.t(), term()) ::
          {:ok,
           %{
             secret: String.t(),
             previous_secret: String.t() | nil,
             previous_secret_expires_at: DateTime.t() | nil
           }}
          | {:error, :unauthorized | :not_found}
  def reveal_account_secret(scope, id) do
    account_manage_transaction(scope, [refuse_impersonation: true], fn resolved ->
      do_reveal_secret(scope, resolved, {:account, scope.account.id}, id)
    end)
  end

  @doc """
  Rotates an installation-wide endpoint's secret. Accepts optional `"secret"`
  (to paste a provider-issued secret; omit or blank to generate one) and
  `"overlap_hours"` (integer `0..168`, default `24`; `0` invalidates the old
  secret immediately).

  Refused while impersonating. The returned struct carries the new secret.
  """
  @spec rotate_secret(Scope.t(), term(), map()) ::
          {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | :unauthorized | :not_found}
  def rotate_secret(scope, id, attrs \\ %{}) when is_map(attrs) do
    attrs = stringify_keys(attrs)

    superadmin_transaction(scope, [refuse_impersonation: true], fn ->
      do_rotate_secret(scope, nil, :installation, id, attrs)
    end)
  end

  @doc """
  Rotates an account endpoint's secret (`inbound_webhooks:manage`). Refused
  while impersonating. The returned struct carries the new secret.
  """
  @spec rotate_account_secret(Scope.t(), term(), map()) ::
          {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | :unauthorized | :not_found}
  def rotate_account_secret(scope, id, attrs \\ %{}) when is_map(attrs) do
    attrs = stringify_keys(attrs)

    account_manage_transaction(scope, [refuse_impersonation: true], fn resolved ->
      do_rotate_secret(scope, resolved, {:account, scope.account.id}, id, attrs)
    end)
  end

  ## Events and replay

  @doc """
  Lists installation-wide inbound events, newest first, with cursor pagination.

  Options: `endpoint_id`, `status` (`:pending | :processed | :ignored | :failed`),
  `event_type`, `since` (`DateTime`), `until` (`DateTime`), `limit` (1..100,
  default 50), `after` (cursor event id).
  """
  @spec list_events(Scope.t(), keyword()) ::
          {:ok, %{events: [Event.t()], next_after: String.t() | nil}}
          | {:error, :unauthorized}
  def list_events(scope, opts \\ []) do
    with :ok <- require_superadmin(scope) do
      {:ok, do_list_events(:installation, opts)}
    end
  end

  @doc "Lists the account's inbound events, newest first, with cursor pagination (`inbound_webhooks:view`)."
  @spec list_account_events(Scope.t(), keyword()) ::
          {:ok, %{events: [Event.t()], next_after: String.t() | nil}}
          | {:error, :unauthorized}
  def list_account_events(scope, opts \\ []) do
    with :ok <- can_view_account(scope) do
      {:ok, do_list_events({:account, scope.account.id}, opts)}
    end
  end

  @doc "Fetches one installation-wide event with its endpoint and attempts (oldest first)."
  @spec get_event(Scope.t(), term()) ::
          {:ok, Event.t()} | {:error, :unauthorized | :not_found}
  def get_event(scope, id) do
    with :ok <- require_superadmin(scope) do
      do_get_event(:installation, id)
    end
  end

  @doc "Fetches one account event with its endpoint and attempts, oldest first (`inbound_webhooks:view`)."
  @spec get_account_event(Scope.t(), term()) ::
          {:ok, Event.t()} | {:error, :unauthorized | :not_found}
  def get_account_event(scope, id) do
    with :ok <- can_view_account(scope) do
      do_get_event({:account, scope.account.id}, id)
    end
  end

  @doc """
  Queues a manual replay of an installation-wide inbound event. Works for any
  status (`failed`, `processed`, `ignored`, `pending`) while its handler is
  still eligible.
  """
  @spec replay_event(Scope.t(), term()) ::
          {:ok, Event.t()} | {:error, :unauthorized | :not_found | :handler_ineligible}
  def replay_event(scope, id) do
    superadmin_transaction(scope, [], fn ->
      do_replay_event(scope, nil, :installation, id)
    end)
  end

  @doc """
  Queues a manual replay of an account inbound event (`inbound_webhooks:manage`).
  Refuses if the event's handler is no longer eligible for account endpoints.
  """
  @spec replay_account_event(Scope.t(), term()) ::
          {:ok, Event.t()} | {:error, :unauthorized | :not_found | :handler_ineligible}
  def replay_account_event(scope, id) do
    account_manage_transaction(scope, [], fn resolved ->
      do_replay_event(scope, resolved, {:account, scope.account.id}, id)
    end)
  end

  ## Shared scoped operations

  defp do_list_endpoints(owner) do
    from(e in Endpoint, order_by: [desc: e.inserted_at, desc: e.id])
    |> where_owner(owner)
    |> Repo.all()
  end

  defp do_create_endpoint(scope, owner, attrs) do
    attrs = stringify_keys(attrs)
    {provided_secret, attrs} = Map.pop(attrs, "secret")
    service_account_id = Map.get(attrs, "service_account_id")

    changeset =
      %Endpoint{account_id: owner_account_id(owner), token: Endpoint.new_token()}
      |> Endpoint.create_changeset(attrs)
      |> Authority.reject_owner(attrs)
      |> Authority.assign()
      |> put_initial_secret(provided_secret)
      |> validate_binding_attr(owner, attrs["handler"], blank_to_nil(service_account_id))

    with {:ok, endpoint} <- Repo.insert(changeset) do
      audit(scope, "inbound_webhook_endpoint.created", endpoint, %{
        "handler" => endpoint.handler,
        "auth_type" => Atom.to_string(endpoint.auth_type)
      })

      {:ok, endpoint}
    end
  end

  defp do_update_endpoint(scope, owner, id, attrs) do
    attrs = stringify_keys(attrs)
    {enabled, attrs} = Map.pop(attrs, "enabled")

    with {:ok, endpoint} <- fetch_endpoint(owner, id, lock: true),
         changeset = Endpoint.update_changeset(endpoint, attrs) |> Authority.reject_owner(attrs),
         :ok <- authorize_edit(endpoint, changeset, enabled),
         :ok <- refuse_auth_change_while_impersonating(scope, changeset),
         {:ok, endpoint} <- Repo.update(changeset) do
      audit_update(scope, endpoint, changeset)
      toggle_enabled(scope, endpoint, enabled)
    end
  end

  defp authorize_edit(endpoint, changeset, enabled) do
    if enabled in [true, "true"] or Map.has_key?(changeset.changes, :auth_type) or
         Map.has_key?(changeset.changes, :auth_config) do
      Authority.eligible(endpoint)
    else
      :ok
    end
  end

  defp do_delete_endpoint(scope, owner, id) do
    with {:ok, endpoint} <- fetch_endpoint(owner, id, lock: true),
         {:ok, endpoint} <- Repo.delete(endpoint) do
      audit(scope, "inbound_webhook_endpoint.deleted", endpoint, %{
        "handler" => endpoint.handler
      })

      {:ok, endpoint}
    end
  end

  defp do_reveal_secret(scope, resolved, owner, id) do
    with {:ok, endpoint} <- fetch_endpoint(owner, id),
         :ok <- check_trigger(scope, resolved, owner, endpoint.handler, endpoint.current_grant_id) do
      audit(scope, "inbound_webhook_endpoint.secret_revealed", endpoint)
      {:ok, secrets_map(endpoint)}
    end
  end

  defp do_rotate_secret(scope, resolved, owner, id, attrs) do
    with {:ok, endpoint} <- fetch_endpoint(owner, id, lock: true),
         :ok <- check_trigger(scope, resolved, owner, endpoint.handler, endpoint.current_grant_id),
         {:ok, new_secret} <- resolve_secret(endpoint, attrs["secret"]),
         {:ok, overlap_hours} <- resolve_overlap_hours(endpoint, attrs["overlap_hours"]) do
      {prev_secret, prev_expires} = rotation_previous(endpoint.secret, overlap_hours)

      {:ok, updated} =
        endpoint
        |> Ecto.Changeset.change(
          secret: new_secret,
          previous_secret: prev_secret,
          previous_secret_expires_at: prev_expires
        )
        |> Repo.update()

      audit(scope, "inbound_webhook_endpoint.secret_rotated", updated, %{
        "overlap_hours" => overlap_hours
      })

      {:ok, updated}
    end
  end

  defp do_list_events(owner, opts) do
    limit = opts |> Keyword.get(:limit, 50) |> max(1) |> min(100)

    query =
      from(ev in Event,
        order_by: [desc: ev.received_at, desc: ev.id],
        limit: ^(limit + 1),
        preload: [
          endpoint: ^from(ep in Endpoint, select: struct(ep, [:id, :name, :handler, :token]))
        ]
      )
      |> where_owner(owner)

    query = Enum.reduce(opts, query, &filter_events(&1, &2, owner))
    rows = Repo.all(query)

    {events, next_after} =
      if length(rows) > limit do
        page = Enum.take(rows, limit)
        {page, List.last(page).id}
      else
        {rows, nil}
      end

    %{events: events, next_after: next_after}
  end

  defp do_get_event(owner, id) do
    with {:ok, event} <- fetch_event(owner, id) do
      attempts_query = from a in Attempt, order_by: [asc: a.attempted_at, asc: a.id]
      {:ok, Repo.preload(event, [:endpoint, attempts: attempts_query])}
    end
  end

  defp do_replay_event(scope, resolved, owner, id) do
    with {:ok, event} <- fetch_event(owner, id),
         :ok <- check_handler_eligible(event.handler, owner_scope(owner)),
         :ok <- Authority.eligible(event),
         :ok <- check_replay_grant(owner, event),
         :ok <- check_trigger(scope, resolved, owner, event.handler, event.grant_id) do
      enqueue!(%{"ids" => [event.id], "manual" => true})

      Audit.log(scope, "inbound_webhook_event.replayed", {"inbound_webhook_event", event.id},
        metadata: %{"endpoint_id" => event.endpoint_id, "handler" => event.handler}
      )

      {:ok, event}
    end
  end

  ## Action grant helpers

  # Account action endpoints need a service account; nothing else takes one.
  defp validate_binding_attr(changeset, {:account, _}, handler, sa_id) do
    case {account_action(handler), sa_id} do
      {nil, nil} -> changeset
      {nil, _} -> Ecto.Changeset.add_error(changeset, :service_account_id, "is not allowed")
      {_, nil} -> Ecto.Changeset.add_error(changeset, :service_account_id, "can't be blank")
      _ -> changeset
    end
  end

  defp validate_binding_attr(changeset, :installation, _handler, nil), do: changeset

  defp validate_binding_attr(changeset, :installation, _handler, _sa_id),
    do: Ecto.Changeset.add_error(changeset, :service_account_id, "is not allowed")

  # The action module behind an account-capable handler key, or nil.
  defp account_action(key) do
    with {:ok, mod} <- Catalog.fetch(key),
         true <- Action.action?(mod) and Handler.allows_scope?(mod, :account) do
      mod
    else
      _ -> nil
    end
  end

  defp account_id(%Scope{account: %Account{id: id}}), do: id
  defp account_id(_scope), do: nil

  defp live_human_member?(%Scope{impersonator: nil, execution: nil} = scope),
    do: match?({:membership, _}, Scope.principal(scope))

  defp live_human_member?(_scope), do: false

  defp binding_transaction(scope, fun) do
    if live_human_member?(scope) do
      Authorization.change_permissions(scope, "inbound_webhooks:manage", fun)
    else
      {:error, :unauthorized}
    end
  end

  defp holds(scope, resolved, names) do
    merged = Map.merge(scope, resolved)

    if Enum.all?(names, fn name ->
         MapSet.member?(resolved.permissions, name) and Policy.check(merged, name, nil) == :ok
       end),
       do: :ok,
       else: {:error, :unauthorized}
  end

  defp bind(scope, resolved, endpoint, service_account_id) do
    permissions = Action.permissions(account_action(endpoint.handler))

    with true <- permissions != [] || {:error, :invalid_action},
         :ok <-
           holds(scope, resolved, [
             "service_accounts:view",
             "service_accounts:delegate" | permissions
           ]),
         {:ok, service, effective} <-
           service_account(endpoint.account_id, service_account_id, resolved.allowed_permissions),
         true <- Enum.all?(permissions, &MapSet.member?(effective, &1)) || {:error, :unauthorized} do
      grant =
        Repo.insert!(%Grant{
          account_id: endpoint.account_id,
          endpoint_id: endpoint.id,
          service_account_id: service.id,
          service_account_generation: service.generation,
          handler: endpoint.handler,
          permissions: permissions,
          created_by_id: scope.user.id
        })

      Repo.update_all(from(e in Endpoint, where: e.id == ^endpoint.id),
        set: [current_grant_id: grant.id, updated_at: DateTime.utc_now()]
      )

      action =
        if endpoint.current_grant_id,
          do: "inbound_webhook_grant.replaced",
          else: "inbound_webhook_grant.created"

      audit(scope, action, endpoint, %{
        "grant_id" => grant.id,
        "replaced_grant_id" => endpoint.current_grant_id,
        "service_account_id" => service.id,
        "permissions" => permissions
      })

      {:ok, grant}
    end
  end

  # The active service account in `account_id` with its effective permissions,
  # share-locked so a concurrent suspension waits for this binding.
  defp service_account(account_id, id, allowed) do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         %ServiceAccount{} = service <-
           Repo.one(
             from s in ServiceAccount,
               where: s.account_id == ^account_id and s.id == ^id and s.status == :active,
               lock: "FOR SHARE"
           ) do
      effective =
        from(p in ServiceAccount.Permission,
          where: p.account_id == ^account_id and p.service_account_id == ^id,
          select: p.name
        )
        |> Repo.all()
        |> MapSet.new()
        |> MapSet.intersection(allowed)
        |> MapSet.intersection(ServiceAccounts.safe_permissions())

      {:ok, service, effective}
    else
      _ -> {:error, :invalid_service_account}
    end
  end

  defp fetch_grant(endpoint, id) do
    with {:ok, uuid} <- cast_id(id),
         %Grant{} = grant <-
           Repo.one(
             from g in Grant,
               where: g.id == ^uuid and g.endpoint_id == ^endpoint.id,
               lock: "FOR UPDATE"
           ) do
      {:ok, grant}
    else
      _ -> {:error, :not_found}
    end
  end

  defp revoke(_scope, _endpoint, %Grant{revoked_at: %DateTime{}} = grant, _reason),
    do: {:ok, grant}

  defp revoke(scope, endpoint, grant, reason) do
    revoked =
      grant
      |> Ecto.Changeset.change(
        revoked_at: DateTime.utc_now(),
        revoked_by_id: scope.user.id,
        revoke_reason: reason
      )
      |> Repo.update!()

    audit(scope, "inbound_webhook_grant.revoked", endpoint, %{
      "grant_id" => grant.id,
      "service_account_id" => grant.service_account_id,
      "reason" => reason
    })

    if endpoint.current_grant_id == grant.id and endpoint.enabled do
      {:ok, _} = do_set_enabled(scope, endpoint, false)
    end

    {:ok, revoked}
  end

  # An account action endpoint accepts events only under an unrevoked grant.
  defp check_intake_grant(%Endpoint{account_id: nil}), do: :ok

  defp check_intake_grant(%Endpoint{} = endpoint) do
    cond do
      account_action(endpoint.handler) == nil -> :ok
      active_grant(endpoint.current_grant_id) -> :ok
      true -> {:error, :grant_required}
    end
  end

  defp active_grant(nil), do: nil

  defp active_grant(id) do
    Repo.one(
      from g in Grant,
        join: s in ServiceAccount,
        on: s.id == g.service_account_id and s.account_id == g.account_id,
        where:
          g.id == ^id and is_nil(g.revoked_at) and s.status == :active and
            s.generation == g.service_account_generation,
        select: g
    )
  end

  defp check_trigger(_scope, _resolved, :installation, _handler, _grant_id), do: :ok

  defp check_trigger(scope, resolved, {:account, _}, handler, grant_id) do
    action_mod = account_action(handler)

    cond do
      is_nil(action_mod) and is_nil(grant_id) ->
        :ok

      is_nil(grant_id) ->
        check_trigger_permissions(scope, resolved, Action.permissions(action_mod))

      true ->
        check_trigger_grant(scope, resolved, action_mod, grant_id)
    end
  end

  defp check_trigger_grant(scope, resolved, action_mod, grant_id) do
    case Repo.get(Grant, grant_id) do
      %Grant{} = grant ->
        action_perms = if action_mod, do: Action.permissions(action_mod), else: []
        perms = Enum.uniq(action_perms ++ grant.permissions)
        check_trigger_permissions(scope, resolved, perms)

      nil ->
        {:error, :unauthorized}
    end
  end

  defp check_trigger_permissions(scope, resolved, permissions) do
    if live_human_member?(scope) do
      holds(scope, resolved, ["service_accounts:view", "service_accounts:delegate" | permissions])
    else
      {:error, :unauthorized}
    end
  end

  defp check_replay_grant(owner, event) do
    cond do
      owner == :installation or account_action(event.handler) == nil -> :ok
      is_nil(event.grant_id) -> {:error, :grant_required}
      active_grant(event.grant_id) -> :ok
      true -> {:error, :grant_revoked}
    end
  end

  defp check_handler_eligible(handler_key, target_scope) do
    if Catalog.eligible?(handler_key, target_scope), do: :ok, else: {:error, :handler_ineligible}
  end

  defp rotation_previous(_current, 0), do: {nil, nil}

  defp rotation_previous(current, overlap_hours),
    do: {current, DateTime.add(DateTime.utc_now(), overlap_hours * 3600)}

  ## Private helpers

  defp sanitize_headers(endpoint, headers) do
    {:ok, handler} = Catalog.descriptor(endpoint.handler)

    stripped =
      case {endpoint.auth_type, get_in(endpoint.auth_config || %{}, ["header"])} do
        {kind, header} when kind in [:header_secret, :hmac_sha256] and is_binary(header) ->
          [String.downcase(header) | @always_stripped_headers]

        _ ->
          @always_stripped_headers
      end

    stripped = Catalog.sensitive_headers(handler) ++ stripped

    headers
    |> Enum.reject(fn {k, _v} -> String.downcase(k) in stripped end)
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      key = String.downcase(k)
      Map.update(acc, key, v, &(&1 <> ", " <> v))
    end)
  end

  defp insert_event(endpoint, attrs, now) do
    row = %{
      id: Ecto.UUID.generate(),
      endpoint_id: endpoint.id,
      account_id: endpoint.account_id,
      grant_id: endpoint.current_grant_id,
      handler: endpoint.handler,
      external_id: Map.get(attrs, :external_id),
      event_type: Map.get(attrs, :event_type),
      status: :pending,
      raw_body: Map.fetch!(attrs, :raw_body),
      headers: sanitize_headers(endpoint, Map.get(attrs, :headers, %{})),
      attempt_count: 0,
      next_attempt_at: now,
      received_at: now,
      inserted_at: now,
      updated_at: now
    }

    row =
      row
      |> Map.merge(Authority.owner(endpoint))
      |> Map.put(:plugin_generation, endpoint.plugin_generation)

    opts =
      if is_binary(row.external_id) and row.external_id != "" do
        [
          on_conflict: :nothing,
          conflict_target:
            {:unsafe_fragment, "(endpoint_id, external_id) WHERE external_id IS NOT NULL"},
          returning: true
        ]
      else
        [returning: true]
      end

    case Repo.insert_all(Event, [row], opts) do
      {1, [event]} -> {:inserted, event}
      {0, []} -> :duplicate
    end
  end

  defp require_superadmin(%Scope{user: %User{superadmin: true}}), do: :ok
  defp require_superadmin(_scope), do: {:error, :unauthorized}

  defp can_view_account(%Scope{account: %Account{}} = scope) do
    case Authorization.authorize(scope, "inbound_webhooks:view") do
      {:ok, _resolved} -> :ok
      {:error, _} -> {:error, :unauthorized}
    end
  end

  defp can_view_account(_scope), do: {:error, :unauthorized}

  defp account_manage_transaction(scope, opts, fun) do
    refuse_impersonation? = Keyword.get(opts, :refuse_impersonation, false)

    with :ok <- maybe_refuse_impersonation(scope, refuse_impersonation?) do
      Repo.transaction(fn -> manage_locked(scope, fun) end)
    end
  end

  defp manage_locked(scope, fun) do
    Store.installation_lock()

    result =
      Authorization.permission_transaction(scope, "inbound_webhooks:manage", fn resolved ->
        Store.access(scope.account.id)
        invoke_transaction(fun, resolved)
      end)

    case result do
      {:ok, value} -> value
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp invoke_transaction(fun, resolved) when is_function(fun, 1), do: fun.(resolved)
  defp invoke_transaction(fun, _resolved), do: fun.()

  defp owner_account_id(:installation), do: nil
  defp owner_account_id({:account, account_id}), do: account_id

  defp owner_scope(:installation), do: :installation
  defp owner_scope({:account, _account_id}), do: :account

  defp where_owner(query, :installation), do: where(query, [q], is_nil(q.account_id))

  defp where_owner(query, {:account, account_id}),
    do: where(query, [q], q.account_id == ^account_id)

  defp superadmin_transaction(scope, opts, fun) do
    refuse_impersonation? = Keyword.get(opts, :refuse_impersonation, false)

    with :ok <- require_superadmin(scope),
         :ok <- maybe_refuse_impersonation(scope, refuse_impersonation?) do
      Repo.transaction(fn -> run_in_transaction(scope, fun) end)
    end
  end

  defp run_in_transaction(scope, fun) do
    Store.installation_lock()

    with :ok <- verify_superadmin_in_db(scope),
         {:ok, result} <- fun.() do
      result
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp verify_superadmin_in_db(%Scope{user: %User{id: user_id}}) do
    case Repo.one(from u in User, where: u.id == ^user_id and u.superadmin == true, select: u.id) do
      nil -> {:error, :unauthorized}
      _id -> :ok
    end
  end

  defp maybe_refuse_impersonation(scope, true) do
    if Scope.impersonating?(scope), do: {:error, :unauthorized}, else: :ok
  end

  defp maybe_refuse_impersonation(_scope, false), do: :ok

  defp refuse_auth_change_while_impersonating(scope, changeset) do
    if Map.has_key?(changeset.changes, :auth_type) or
         Map.has_key?(changeset.changes, :auth_config) do
      maybe_refuse_impersonation(scope, true)
    else
      :ok
    end
  end

  defp put_initial_secret(changeset, provided) do
    auth_type = Ecto.Changeset.get_field(changeset, :auth_type)

    case blank_to_nil(provided) do
      nil ->
        if auth_type do
          Ecto.Changeset.put_change(changeset, :secret, Endpoint.new_secret(auth_type))
        else
          changeset
        end

      raw ->
        case Endpoint.validate_secret(auth_type, raw) do
          :ok -> Ecto.Changeset.put_change(changeset, :secret, String.trim(raw))
          {:error, msg} -> Ecto.Changeset.add_error(changeset, :secret, msg)
        end
    end
  end

  defp resolve_secret(endpoint, provided) do
    case blank_to_nil(provided) do
      nil ->
        {:ok, Endpoint.new_secret(endpoint.auth_type)}

      raw ->
        case Endpoint.validate_secret(endpoint.auth_type, raw) do
          :ok ->
            {:ok, String.trim(raw)}

          {:error, msg} ->
            {:error,
             endpoint |> Ecto.Changeset.change() |> Ecto.Changeset.add_error(:secret, msg)}
        end
    end
  end

  defp resolve_overlap_hours(_endpoint, nil), do: {:ok, @default_overlap_hours}
  defp resolve_overlap_hours(_endpoint, ""), do: {:ok, @default_overlap_hours}

  defp resolve_overlap_hours(_endpoint, hours)
       when is_integer(hours) and hours >= 0 and hours <= @max_overlap_hours,
       do: {:ok, hours}

  defp resolve_overlap_hours(endpoint, hours) when is_binary(hours) do
    case Integer.parse(String.trim(hours)) do
      {n, ""} when n >= 0 and n <= @max_overlap_hours ->
        {:ok, n}

      _ ->
        {:error,
         endpoint
         |> Ecto.Changeset.change()
         |> Ecto.Changeset.add_error(
           :previous_secret_expires_at,
           "overlap_hours must be an integer between 0 and #{@max_overlap_hours}"
         )}
    end
  end

  defp resolve_overlap_hours(endpoint, _other) do
    {:error,
     endpoint
     |> Ecto.Changeset.change()
     |> Ecto.Changeset.add_error(
       :previous_secret_expires_at,
       "overlap_hours must be an integer between 0 and #{@max_overlap_hours}"
     )}
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(val) when is_binary(val) do
    if String.trim(val) == "", do: nil, else: val
  end

  defp blank_to_nil(other), do: other

  defp toggle_enabled(scope, %Endpoint{enabled: false} = endpoint, enabled)
       when enabled in [true, "true"],
       do: do_set_enabled(scope, endpoint, true)

  defp toggle_enabled(scope, %Endpoint{enabled: true} = endpoint, enabled)
       when enabled in [false, "false"],
       do: do_set_enabled(scope, endpoint, false)

  defp toggle_enabled(_scope, endpoint, _enabled), do: {:ok, endpoint}

  defp do_set_enabled(_scope, %Endpoint{enabled: true} = endpoint, true) do
    with :ok <- Authority.eligible(endpoint), do: {:ok, endpoint}
  end

  defp do_set_enabled(_scope, %Endpoint{enabled: same} = endpoint, same), do: {:ok, endpoint}

  defp do_set_enabled(scope, endpoint, true = enabled) do
    with :ok <- Authority.eligible(endpoint),
         :ok <- check_intake_grant(endpoint),
         do: write_enabled(scope, endpoint, enabled)
  end

  defp do_set_enabled(scope, endpoint, enabled), do: write_enabled(scope, endpoint, enabled)

  defp write_enabled(scope, endpoint, enabled) do
    {:ok, updated} = endpoint |> Ecto.Changeset.change(enabled: enabled) |> Repo.update()

    action =
      if enabled,
        do: "inbound_webhook_endpoint.enabled",
        else: "inbound_webhook_endpoint.disabled"

    audit(scope, action, updated)
    {:ok, updated}
  end

  defp audit_update(_scope, _endpoint, %{changes: changes}) when changes == %{}, do: :ok

  defp audit_update(scope, endpoint, changeset) do
    audit(scope, "inbound_webhook_endpoint.updated", endpoint, %{
      "fields" => changeset.changes |> Map.keys() |> Enum.map(&Atom.to_string/1)
    })
  end

  defp secrets_map(endpoint) do
    case Endpoint.previous_secret_if_active(endpoint) do
      nil ->
        %{secret: endpoint.secret, previous_secret: nil, previous_secret_expires_at: nil}

      prev ->
        %{
          secret: endpoint.secret,
          previous_secret: prev,
          previous_secret_expires_at: endpoint.previous_secret_expires_at
        }
    end
  end

  defp fetch_endpoint(owner, id, opts \\ []) do
    with {:ok, uuid} <- cast_id(id) do
      query = from(e in Endpoint, where: e.id == ^uuid) |> where_owner(owner)
      query = if opts[:lock], do: lock(query, "FOR UPDATE"), else: query

      case Repo.one(query) do
        nil -> {:error, :not_found}
        endpoint -> {:ok, endpoint}
      end
    end
  end

  defp fetch_event(owner, id) do
    with {:ok, uuid} <- cast_id(id) do
      query = from(ev in Event, where: ev.id == ^uuid) |> where_owner(owner)

      case Repo.one(query) do
        nil -> {:error, :not_found}
        event -> {:ok, event}
      end
    end
  end

  defp filter_events({:endpoint_id, id}, query, _owner) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> where(query, [ev], ev.endpoint_id == ^uuid)
      :error -> where(query, false)
    end
  end

  defp filter_events({:status, status}, query, _owner)
       when status in [:pending, :processed, :ignored, :failed],
       do: where(query, [ev], ev.status == ^status)

  defp filter_events({:event_type, type}, query, _owner) when is_binary(type) and type != "",
    do: where(query, [ev], ev.event_type == ^type)

  defp filter_events({:event_type_ilike, pattern}, query, _owner)
       when is_binary(pattern) and pattern != "",
       do: where(query, [ev], ilike(ev.event_type, ^pattern))

  defp filter_events({:since, %DateTime{} = since}, query, _owner),
    do: where(query, [ev], ev.received_at >= ^since)

  defp filter_events({:until, %DateTime{} = until_at}, query, _owner),
    do: where(query, [ev], ev.received_at <= ^until_at)

  defp filter_events({:after, id}, query, owner) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{received_at: at} <-
           Repo.one(
             from(ev in Event, where: ev.id == ^uuid, select: %{received_at: ev.received_at})
             |> where_owner(owner)
           ) do
      where(query, [ev], ev.received_at < ^at or (ev.received_at == ^at and ev.id < ^uuid))
    else
      _ -> where(query, false)
    end
  end

  defp filter_events(_other, query, _owner), do: query

  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp stringify_keys(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp audit(scope, action, endpoint, metadata \\ %{}) do
    Audit.log(scope, action, {"inbound_webhook_endpoint", endpoint.id}, metadata: metadata)
  end
end
