defmodule GoodBase.Webhooks.Inbound do
  @moduledoc """
  Context for inbound webhook receiver endpoints, event persistence, and
  processing.

  Installation-wide management functions take a `GoodBase.Accounts.Scope`
  first and require `scope.user.superadmin == true` (verified against the
  database inside every write transaction). Impersonating superadmins are
  refused endpoint creation, auth changes, secret reveal, and secret
  rotation. Every write logs to `GoodBase.Audit.log/4` inside its
  transaction.
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.{Audit, Repo}
  alias GoodBase.Webhooks.Inbound.{Attempt, Catalog, Endpoint, Event, Handler, ProcessJob}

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
  @spec record_event(Endpoint.t(), map()) :: {:ok, Event.t() | :duplicate}
  def record_event(%Endpoint{} = endpoint, attrs) when is_map(attrs) do
    now = Map.get(attrs, :received_at, DateTime.utc_now())

    Repo.transaction(fn ->
      case insert_event(endpoint, attrs, now) do
        {:inserted, event} ->
          Repo.update_all(
            from(e in Endpoint, where: e.id == ^endpoint.id),
            set: [last_received_at: now, updated_at: now]
          )

          enqueue!(%{"ids" => [event.id]})
          event

        :duplicate ->
          :duplicate
      end
    end)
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

  @doc "Lists all registered inbound handlers (superadmin only)."
  @spec list_handlers(Scope.t()) :: {:ok, [map()]} | {:error, :unauthorized}
  def list_handlers(scope) do
    with :ok <- require_superadmin(scope) do
      {:ok, Enum.map(Catalog.handlers(), &format_handler/1)}
    end
  end

  defp format_handler(mod) do
    {:ok, normalized} = Handler.normalize_verifier(mod.verifier())

    {verifier_mode, auth_type, auth_config} =
      case normalized do
        :configurable -> {:configurable, nil, %{}}
        {type, config} -> {:pinned, type, config}
      end

    %{
      key: mod.key(),
      name: mod.name(),
      description: mod.description(),
      verifier_mode: verifier_mode,
      auth_type: auth_type,
      auth_config: auth_config
    }
  end

  ## Endpoints (installation-wide, superadmin only)

  @doc "Lists all installation-wide inbound endpoints, newest first."
  @spec list_endpoints(Scope.t()) :: {:ok, [Endpoint.t()]} | {:error, :unauthorized}
  def list_endpoints(scope) do
    with :ok <- require_superadmin(scope) do
      {:ok,
       Repo.all(
         from e in Endpoint,
           where: is_nil(e.account_id),
           order_by: [desc: e.inserted_at, desc: e.id]
       )}
    end
  end

  @doc "Fetches one installation-wide inbound endpoint."
  @spec get_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def get_endpoint(scope, id) do
    with :ok <- require_superadmin(scope), do: fetch_endpoint(id)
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
    attrs = stringify_keys(attrs)
    {provided_secret, attrs} = Map.pop(attrs, "secret")

    superadmin_transaction(scope, [refuse_impersonation: true], fn ->
      changeset =
        %Endpoint{account_id: nil, token: Endpoint.new_token()}
        |> Endpoint.create_changeset(attrs)
        |> put_initial_secret(provided_secret)

      with {:ok, endpoint} <- Repo.insert(changeset) do
        audit(scope, "inbound_webhook_endpoint.created", endpoint, %{
          "handler" => endpoint.handler,
          "auth_type" => Atom.to_string(endpoint.auth_type)
        })

        {:ok, endpoint}
      end
    end)
  end

  @doc """
  Updates `name`, `description`, `enabled`, and (for `:configurable` handlers)
  `auth_type` and `auth_config`. Refuses auth changes while impersonating.
  """
  @spec update_endpoint(Scope.t(), term(), map()) ::
          {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | :unauthorized | :not_found}
  def update_endpoint(scope, id, attrs) when is_map(attrs) do
    attrs = stringify_keys(attrs)
    {enabled, attrs} = Map.pop(attrs, "enabled")

    superadmin_transaction(scope, [], fn ->
      with {:ok, endpoint} <- fetch_endpoint(id, lock: true),
           changeset = Endpoint.update_changeset(endpoint, attrs),
           :ok <- refuse_auth_change_while_impersonating(scope, changeset),
           {:ok, endpoint} <- Repo.update(changeset) do
        audit_update(scope, endpoint, changeset)
        toggle_enabled(scope, endpoint, enabled)
      end
    end)
  end

  @doc "Enables an installation-wide inbound endpoint."
  @spec enable_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def enable_endpoint(scope, id) do
    superadmin_transaction(scope, [], fn ->
      with {:ok, endpoint} <- fetch_endpoint(id, lock: true),
           do: do_set_enabled(scope, endpoint, true)
    end)
  end

  @doc "Disables an installation-wide inbound endpoint."
  @spec disable_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def disable_endpoint(scope, id) do
    superadmin_transaction(scope, [], fn ->
      with {:ok, endpoint} <- fetch_endpoint(id, lock: true),
           do: do_set_enabled(scope, endpoint, false)
    end)
  end

  @doc "Deletes an installation-wide inbound endpoint with its events and attempts."
  @spec delete_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def delete_endpoint(scope, id) do
    superadmin_transaction(scope, [], fn ->
      with {:ok, endpoint} <- fetch_endpoint(id, lock: true),
           {:ok, endpoint} <- Repo.delete(endpoint) do
        audit(scope, "inbound_webhook_endpoint.deleted", endpoint, %{
          "handler" => endpoint.handler
        })

        {:ok, endpoint}
      end
    end)
  end

  ## Secrets

  @doc """
  Reveals the endpoint's current secret plus its previous secret and expiry
  while still active. Refused while impersonating.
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
      with {:ok, endpoint} <- fetch_endpoint(id) do
        audit(scope, "inbound_webhook_endpoint.secret_revealed", endpoint)
        {:ok, secrets_map(endpoint)}
      end
    end)
  end

  @doc """
  Rotates the endpoint's secret. Accepts optional `"secret"` (to paste a
  provider-issued secret; omit or blank to generate one) and `"overlap_hours"`
  (integer `0..168`, default `24`; `0` invalidates the old secret immediately).

  Refused while impersonating. The returned struct carries the new secret.
  """
  @spec rotate_secret(Scope.t(), term(), map()) ::
          {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | :unauthorized | :not_found}
  def rotate_secret(scope, id, attrs \\ %{}) when is_map(attrs) do
    attrs = stringify_keys(attrs)

    superadmin_transaction(scope, [refuse_impersonation: true], fn ->
      do_rotate_secret(scope, id, attrs)
    end)
  end

  defp do_rotate_secret(scope, id, attrs) do
    with {:ok, endpoint} <- fetch_endpoint(id, lock: true),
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

  defp rotation_previous(_current, 0), do: {nil, nil}

  defp rotation_previous(current, overlap_hours),
    do: {current, DateTime.add(DateTime.utc_now(), overlap_hours * 3600)}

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
      limit = opts |> Keyword.get(:limit, 50) |> max(1) |> min(100)

      query =
        from ev in Event,
          where: is_nil(ev.account_id),
          order_by: [desc: ev.received_at, desc: ev.id],
          limit: ^(limit + 1),
          preload: [
            endpoint: ^from(ep in Endpoint, select: struct(ep, [:id, :name, :handler, :token]))
          ]

      query = Enum.reduce(opts, query, &filter_events/2)
      rows = Repo.all(query)

      {events, next_after} =
        if length(rows) > limit do
          page = Enum.take(rows, limit)
          {page, List.last(page).id}
        else
          {rows, nil}
        end

      {:ok, %{events: events, next_after: next_after}}
    end
  end

  @doc "Fetches one installation-wide event with its endpoint and attempts (oldest first)."
  @spec get_event(Scope.t(), term()) ::
          {:ok, Event.t()} | {:error, :unauthorized | :not_found}
  def get_event(scope, id) do
    with :ok <- require_superadmin(scope),
         {:ok, event} <- fetch_event(id) do
      attempts_query = from a in Attempt, order_by: [asc: a.attempted_at, asc: a.id]
      {:ok, Repo.preload(event, [:endpoint, attempts: attempts_query])}
    end
  end

  @doc """
  Queues a manual replay of an installation-wide inbound event. Works for any
  status (`failed`, `processed`, `ignored`, `pending`).
  """
  @spec replay_event(Scope.t(), term()) ::
          {:ok, Event.t()} | {:error, :unauthorized | :not_found}
  def replay_event(scope, id) do
    superadmin_transaction(scope, [], fn ->
      with {:ok, event} <- fetch_event(id) do
        enqueue!(%{"ids" => [event.id], "manual" => true})

        Audit.log(scope, "inbound_webhook_event.replayed", {"inbound_webhook_event", event.id},
          metadata: %{"endpoint_id" => event.endpoint_id, "handler" => event.handler}
        )

        {:ok, event}
      end
    end)
  end

  ## Private helpers

  defp insert_event(endpoint, attrs, now) do
    row = %{
      id: Ecto.UUID.generate(),
      endpoint_id: endpoint.id,
      account_id: endpoint.account_id,
      handler: endpoint.handler,
      external_id: Map.get(attrs, :external_id),
      event_type: Map.get(attrs, :event_type),
      status: :pending,
      raw_body: Map.fetch!(attrs, :raw_body),
      headers: Map.get(attrs, :headers, %{}),
      attempt_count: 0,
      next_attempt_at: now,
      received_at: now,
      inserted_at: now,
      updated_at: now
    }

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

  defp superadmin_transaction(scope, opts, fun) do
    refuse_impersonation? = Keyword.get(opts, :refuse_impersonation, false)

    with :ok <- require_superadmin(scope),
         :ok <- maybe_refuse_impersonation(scope, refuse_impersonation?) do
      Repo.transaction(fn -> run_in_transaction(scope, fun) end)
    end
  end

  defp run_in_transaction(scope, fun) do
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

  defp do_set_enabled(_scope, %Endpoint{enabled: same} = endpoint, same), do: {:ok, endpoint}

  defp do_set_enabled(scope, endpoint, enabled) do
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

  defp fetch_endpoint(id, opts \\ []) do
    with {:ok, uuid} <- cast_id(id) do
      query = from e in Endpoint, where: e.id == ^uuid and is_nil(e.account_id)
      query = if opts[:lock], do: lock(query, "FOR UPDATE"), else: query

      case Repo.one(query) do
        nil -> {:error, :not_found}
        endpoint -> {:ok, endpoint}
      end
    end
  end

  defp fetch_event(id) do
    with {:ok, uuid} <- cast_id(id) do
      case Repo.one(from ev in Event, where: ev.id == ^uuid and is_nil(ev.account_id)) do
        nil -> {:error, :not_found}
        event -> {:ok, event}
      end
    end
  end

  defp filter_events({:endpoint_id, id}, query) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> where(query, [ev], ev.endpoint_id == ^uuid)
      :error -> where(query, false)
    end
  end

  defp filter_events({:status, status}, query)
       when status in [:pending, :processed, :ignored, :failed],
       do: where(query, [ev], ev.status == ^status)

  defp filter_events({:event_type, type}, query) when is_binary(type) and type != "",
    do: where(query, [ev], ev.event_type == ^type)

  defp filter_events({:event_type_ilike, pattern}, query)
       when is_binary(pattern) and pattern != "",
       do: where(query, [ev], ilike(ev.event_type, ^pattern))

  defp filter_events({:since, %DateTime{} = since}, query),
    do: where(query, [ev], ev.received_at >= ^since)

  defp filter_events({:until, %DateTime{} = until_at}, query),
    do: where(query, [ev], ev.received_at <= ^until_at)

  defp filter_events({:after, id}, query) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{received_at: at} <-
           Repo.one(
             from ev in Event,
               where: ev.id == ^uuid and is_nil(ev.account_id),
               select: %{received_at: ev.received_at}
           ) do
      where(query, [ev], ev.received_at < ^at or (ev.received_at == ^at and ev.id < ^uuid))
    else
      _ -> where(query, false)
    end
  end

  defp filter_events(_other, query), do: query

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
