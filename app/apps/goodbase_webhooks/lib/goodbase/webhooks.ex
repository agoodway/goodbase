defmodule GoodBase.Webhooks do
  @moduledoc """
  Webhooks: signed deliveries of a product's events to each account's
  endpoints, with retries, a delivery log and redelivery.

  An optional upstream app. See "Webhooks" in the umbrella README for
  turning it on, declaring event types and emitting them.

  `emit/4` takes an account id and is called by product code inside its own
  transaction. Every other public function takes a loaded
  `GoodBase.Accounts.Scope` first and is what the settings pages, the API
  and the MCP tools call: reads need `webhooks:view`, writes run in
  `Authorization.permission_transaction/3` with `webhooks:manage`, and both
  only see the scope's account. Failures are `{:error, :unauthorized}`, and
  an id from another account is `{:error, :not_found}`.

  While impersonating, creating an endpoint, changing its URL, revealing a
  secret and rotating one are refused: each hands account data or a
  credential to an outside party beyond the impersonation.

  An endpoint struct always holds its decrypted secrets. Only the reveal and
  rotate results, and the struct `create_endpoint/2` returns, are meant to
  show them; everything that renders an endpoint leaves them out.
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Account, AccountUser, Scope}
  alias GoodBase.{Audit, Authorization, Repo}
  alias GoodBase.Webhooks.{Catalog, DeliverJob, Delivery, Endpoint, Event}

  @max_body 256 * 1024
  @rotation_overlap 24 * 3600
  @enqueue_batch 500

  ## Emitting

  @doc """
  Records `type` with `data` for every enabled endpoint in the account that
  subscribes to it, and enqueues their delivery. Call it inside the
  transaction of the change it reports: a rollback sends nothing.

  `data` is a string-keyed map. Returns `{:ok, nil}` when no endpoint
  subscribes, and `{:error, :payload_too_large}` when the encoded body is
  over 256 KB. Raises `ArgumentError` for a type outside the catalog or
  `data` with non-string keys. Options: `occurred_at` (default now), and
  `skip_endpoints`, a list of endpoint ids that do not get this event even
  when they subscribe to it, for a source that routes an event to some of
  its subscribers.
  """
  @spec emit(Ecto.UUID.t(), String.t(), map(), keyword()) ::
          {:ok, Event.t() | nil} | {:error, :payload_too_large}
  def emit(account_id, type, data, opts \\ []) do
    Catalog.fetch!(type)
    check_data!(data)
    occurred_at = Keyword.get(opts, :occurred_at, DateTime.utc_now())
    skip = Keyword.get(opts, :skip_endpoints, [])

    Repo.transaction(fn ->
      case subscribed_endpoint_ids(account_id, type) -- skip do
        [] -> nil
        endpoint_ids -> record_event(account_id, type, data, occurred_at, endpoint_ids)
      end
    end)
  end

  defp record_event(account_id, type, data, occurred_at, endpoint_ids) do
    case insert_event(account_id, type, data, occurred_at, false) do
      {:ok, event} ->
        insert_and_enqueue(event, endpoint_ids)
        event

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp check_data!(data) when is_map(data) and not is_struct(data) do
    unless string_keyed?(data) do
      raise ArgumentError, "webhook data must be a map with string keys"
    end
  end

  defp check_data!(_data), do: raise(ArgumentError, "webhook data must be a map with string keys")

  defp string_keyed?(map) when is_map(map) and not is_struct(map),
    do: Enum.all?(map, fn {k, v} -> is_binary(k) and string_keyed?(v) end)

  defp string_keyed?(list) when is_list(list), do: Enum.all?(list, &string_keyed?/1)
  defp string_keyed?(_value), do: true

  defp subscribed_endpoint_ids(account_id, type) do
    [source_key | _] = String.split(type, ":", parts: 2)

    from(e in Endpoint,
      where: e.account_id == ^account_id and e.enabled,
      where: ^type in e.event_types or ^"#{source_key}:*" in e.event_types,
      select: e.id
    )
    |> Repo.all()
  end

  defp insert_event(account_id, type, data, occurred_at, test?) do
    id = Ecto.UUID.generate()
    slug = Repo.one!(from a in Account, where: a.id == ^account_id, select: a.slug)

    body =
      Jason.encode!(%{
        "id" => id,
        "type" => type,
        "occurred_at" => DateTime.to_iso8601(occurred_at),
        "account" => slug,
        "data" => data
      })

    if byte_size(body) > @max_body do
      {:error, :payload_too_large}
    else
      {:ok,
       Repo.insert!(%Event{
         id: id,
         account_id: account_id,
         type: type,
         body: body,
         test: test?,
         occurred_at: occurred_at
       })}
    end
  end

  defp insert_and_enqueue(%Event{} = event, endpoint_ids) do
    now = DateTime.utc_now()

    rows =
      for endpoint_id <- endpoint_ids do
        %{
          id: Ecto.UUID.generate(),
          event_id: event.id,
          endpoint_id: endpoint_id,
          account_id: event.account_id,
          status: :pending,
          next_attempt_at: now,
          inserted_at: now,
          updated_at: now
        }
      end

    {_n, _} = Repo.insert_all(Delivery, rows)
    ids = Enum.map(rows, & &1.id)
    enqueue!(%{"ids" => ids})
    ids
  end

  @doc """
  Starts a delivery job for `input` (`%{"ids" => ids}`, plus `"manual" =>
  true` for a redelivery). Internal: the context and the sweep call it.
  """
  @spec enqueue!(map()) :: :ok
  def enqueue!(input) do
    case PgFlow.enqueue(DeliverJob, input) do
      {:ok, _run_id} -> :ok
      {:error, reason} -> raise "webhook delivery not enqueued: #{inspect(reason)}"
    end
  end

  ## Endpoints

  @doc "The account's endpoints, oldest first."
  @spec list_endpoints(Scope.t()) :: {:ok, [Endpoint.t()]} | {:error, :unauthorized}
  def list_endpoints(scope) do
    with :ok <- can_view(scope) do
      {:ok,
       Repo.all(
         from e in Endpoint,
           where: e.account_id == ^scope.account.id,
           order_by: [asc: e.inserted_at, asc: e.id]
       )}
    end
  end

  @doc "One of the account's endpoints."
  @spec get_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def get_endpoint(scope, id) do
    with :ok <- can_view(scope), do: fetch_endpoint(scope, id)
  end

  @doc "A changeset for an endpoint form."
  @spec change_endpoint(Endpoint.t(), map()) :: Ecto.Changeset.t()
  def change_endpoint(%Endpoint{} = endpoint \\ %Endpoint{}, attrs \\ %{}),
    do: Endpoint.changeset(endpoint, attrs)

  @doc """
  Creates an endpoint with a new secret. The returned struct holds the
  secret: show it once. An account has at most `max_endpoints` (20).
  """
  @spec create_endpoint(Scope.t(), map()) ::
          {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def create_endpoint(scope, attrs) do
    manage_as_self(scope, fn ->
      changeset =
        %Endpoint{account_id: scope.account.id, secret: Endpoint.new_secret()}
        |> Endpoint.changeset(attrs)
        |> check_endpoint_cap(scope.account.id)

      with {:ok, endpoint} <- Repo.insert(changeset) do
        audit(scope, "webhook_endpoint.created", endpoint, %{"url_host" => host(endpoint)})
        {:ok, endpoint}
      end
    end)
  end

  defp check_endpoint_cap(changeset, account_id) do
    count = Repo.aggregate(from(e in Endpoint, where: e.account_id == ^account_id), :count)

    if count >= max_endpoints(),
      do:
        Ecto.Changeset.add_error(
          changeset,
          :url,
          "this account already has #{max_endpoints()} endpoints"
        ),
      else: changeset
  end

  @doc """
  Changes `url`, `description`, `event_types` and the auth header
  (`auth_header`, `auth_value`; see `GoodBase.Webhooks.Endpoint`), and turns the endpoint on
  or off with `enabled` (see `enable_endpoint/2` and `disable_endpoint/2`).
  """
  @spec update_endpoint(Scope.t(), term(), map()) ::
          {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | :unauthorized | :not_found}
  def update_endpoint(scope, id, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    {enabled, attrs} = Map.pop(attrs, "enabled")

    manage(scope, fn ->
      with {:ok, endpoint} <- fetch_endpoint(scope, id, lock: true),
           changeset = Endpoint.changeset(endpoint, attrs),
           :ok <- refuse_url_change(scope, changeset),
           {:ok, endpoint} <- Repo.update(changeset) do
        audit_update(scope, endpoint, changeset)
        toggle(scope, endpoint, enabled)
      end
    end)
  end

  defp audit_update(_scope, _endpoint, %{changes: changes}) when changes == %{}, do: :ok

  defp audit_update(scope, endpoint, changeset) do
    audit(scope, "webhook_endpoint.updated", endpoint, %{
      "fields" => changeset.changes |> Map.keys() |> Enum.map(&Atom.to_string/1)
    })
  end

  # The URL and the auth header decide where events and a credential go.
  defp refuse_url_change(scope, changeset) do
    if Enum.any?([:url, :auth_header, :auth_value], &Map.has_key?(changeset.changes, &1)),
      do: refuse_impersonation(scope),
      else: :ok
  end

  defp toggle(scope, %Endpoint{enabled: false} = endpoint, enabled)
       when enabled in [true, "true"],
       do: do_enable(scope, endpoint)

  defp toggle(scope, %Endpoint{enabled: true} = endpoint, enabled)
       when enabled in [false, "false"],
       do: do_disable(scope, endpoint)

  defp toggle(_scope, endpoint, _enabled), do: {:ok, endpoint}

  @doc "Deletes an endpoint with its deliveries and attempts."
  @spec delete_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def delete_endpoint(scope, id) do
    manage(scope, fn ->
      with {:ok, endpoint} <- fetch_endpoint(scope, id, lock: true),
           {:ok, endpoint} <- Repo.delete(endpoint) do
        audit(scope, "webhook_endpoint.deleted", endpoint, %{"url_host" => host(endpoint)})
        {:ok, endpoint}
      end
    end)
  end

  @doc """
  Turns an endpoint on: clears why it was off and its failing clock, and
  sends its pending deliveries now.
  """
  @spec enable_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def enable_endpoint(scope, id) do
    manage(scope, fn ->
      with {:ok, endpoint} <- fetch_endpoint(scope, id, lock: true),
           do: do_enable(scope, endpoint)
    end)
  end

  defp do_enable(_scope, %Endpoint{enabled: true} = endpoint), do: {:ok, endpoint}

  defp do_enable(scope, endpoint) do
    now = DateTime.utc_now()

    {:ok, endpoint} =
      endpoint
      |> Ecto.Changeset.change(
        enabled: true,
        disabled_reason: nil,
        disabled_at: nil,
        failing_since: nil
      )
      |> Repo.update()

    {_n, ids} =
      Repo.update_all(
        from(d in Delivery,
          where: d.endpoint_id == ^endpoint.id and d.status == :pending,
          select: d.id
        ),
        set: [next_attempt_at: now, updated_at: now]
      )

    ids |> Enum.chunk_every(@enqueue_batch) |> Enum.each(&enqueue!(%{"ids" => &1}))
    audit(scope, "webhook_endpoint.enabled", endpoint)
    {:ok, endpoint}
  end

  @doc "Turns an endpoint off by hand. Its pending deliveries wait until it is enabled."
  @spec disable_endpoint(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def disable_endpoint(scope, id) do
    manage(scope, fn ->
      with {:ok, endpoint} <- fetch_endpoint(scope, id, lock: true),
           do: do_disable(scope, endpoint)
    end)
  end

  defp do_disable(_scope, %Endpoint{enabled: false} = endpoint), do: {:ok, endpoint}

  defp do_disable(scope, endpoint) do
    :ok = put_disabled(endpoint, :manual)
    audit(scope, "webhook_endpoint.disabled", endpoint)
    {:ok, Repo.reload!(endpoint)}
  end

  @doc """
  Disables `endpoint` for `reason`, with no scope. Internal: the delivery
  job calls it. For `:gone` and `:failing`, notifies the account's members
  who hold `webhooks:manage` (`notify/4` drops the rest), when the
  notification source is turned on.
  """
  @spec put_disabled(Endpoint.t(), :gone | :failing | :manual, DateTime.t()) :: :ok
  def put_disabled(%Endpoint{} = endpoint, reason, now \\ DateTime.utc_now()) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        {count, _} =
          Repo.update_all(
            from(e in Endpoint, where: e.id == ^endpoint.id and e.enabled),
            set: [enabled: false, disabled_reason: reason, disabled_at: now, updated_at: now]
          )

        if count == 1 and reason in [:gone, :failing], do: notify_disabled(endpoint, reason)
        :ok
      end)

    :ok
  end

  defp notify_disabled(endpoint, reason) do
    if GoodBase.Notifications.Catalog.kind?("webhooks:endpoint_disabled") do
      user_ids =
        Repo.all(
          from au in AccountUser,
            where: au.account_id == ^endpoint.account_id,
            select: au.user_id
        )

      {:ok, _} =
        GoodBase.Notifications.notify(endpoint.account_id, "webhooks:endpoint_disabled", user_ids,
          subject: {"webhook_endpoint", endpoint.id},
          params: %{
            "endpoint_id" => endpoint.id,
            "url" => endpoint.url,
            "reason" => Atom.to_string(reason)
          }
        )
    end

    :ok
  end

  ## Secrets

  @doc """
  The endpoint's secret, and the previous one with its expiry while it still
  signs.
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
    manage_as_self(scope, fn ->
      with {:ok, endpoint} <- fetch_endpoint(scope, id) do
        audit(scope, "webhook_endpoint.secret_revealed", endpoint)
        {:ok, secrets(endpoint)}
      end
    end)
  end

  defp secrets(endpoint) do
    if endpoint.previous_secret && endpoint.previous_secret_expires_at &&
         DateTime.after?(endpoint.previous_secret_expires_at, DateTime.utc_now()) do
      %{
        secret: endpoint.secret,
        previous_secret: endpoint.previous_secret,
        previous_secret_expires_at: endpoint.previous_secret_expires_at
      }
    else
      %{secret: endpoint.secret, previous_secret: nil, previous_secret_expires_at: nil}
    end
  end

  @doc """
  Issues a new secret. The current one keeps signing, next to it, for 24
  hours; a second rotation inside that window replaces it. The returned
  struct holds the new secret.
  """
  @spec rotate_secret(Scope.t(), term()) ::
          {:ok, Endpoint.t()} | {:error, :unauthorized | :not_found}
  def rotate_secret(scope, id) do
    manage_as_self(scope, fn ->
      with {:ok, endpoint} <- fetch_endpoint(scope, id, lock: true) do
        {:ok, endpoint} =
          endpoint
          |> Ecto.Changeset.change(
            secret: Endpoint.new_secret(),
            previous_secret: endpoint.secret,
            previous_secret_expires_at: DateTime.add(DateTime.utc_now(), @rotation_overlap)
          )
          |> Repo.update()

        audit(scope, "webhook_endpoint.secret_rotated", endpoint)
        {:ok, endpoint}
      end
    end)
  end

  ## Test sends and deliveries

  @doc """
  Sends a test event of `type`, with the type's sample as `data`, to this
  endpoint only, whatever it subscribes to. Returns the delivery with its
  event loaded, so a caller without `webhooks:view` needs no second read.
  """
  @spec send_test(Scope.t(), term(), String.t()) ::
          {:ok, Delivery.t()}
          | {:error, :unauthorized | :not_found | :endpoint_disabled | :unknown_event_type}
  def send_test(scope, endpoint_id, type) do
    manage(scope, fn ->
      with {:ok, endpoint} <- fetch_endpoint(scope, endpoint_id),
           :ok <- check_enabled(endpoint),
           {:ok, event_type} <- fetch_type(type),
           {:ok, event} <-
             insert_event(scope.account.id, type, event_type.sample, DateTime.utc_now(), true) do
        [id] = insert_and_enqueue(event, [endpoint.id])
        {:ok, %{Repo.get!(Delivery, id) | event: event}}
      end
    end)
  end

  defp fetch_type(type) do
    case Catalog.fetch(type) do
      {:ok, event_type} -> {:ok, event_type}
      :error -> {:error, :unknown_event_type}
    end
  end

  @doc """
  The account's deliveries, newest first, with each one's event type and
  endpoint URL loaded (not the event body).

  Options: `endpoint_id`, `status` (`:pending | :succeeded | :failed`),
  `event_type`, `since` (a `DateTime`), `limit` (1 to 100, default 50) and
  `after` (the last id of the previous page).
  """
  @spec list_deliveries(Scope.t(), keyword()) ::
          {:ok, [Delivery.t()]} | {:error, :unauthorized}
  def list_deliveries(scope, opts \\ []) do
    with :ok <- can_view(scope) do
      limit = opts |> Keyword.get(:limit, 50) |> max(1) |> min(100)

      query =
        from d in Delivery,
          join: e in assoc(d, :event),
          where: d.account_id == ^scope.account.id,
          order_by: [desc: d.inserted_at, desc: d.id],
          limit: ^limit,
          preload: [
            event: ^from(ev in Event, select: struct(ev, [:id, :type, :test, :occurred_at])),
            endpoint: ^from(en in Endpoint, select: struct(en, [:id, :url]))
          ]

      query = Enum.reduce(opts, query, &filter_deliveries(&1, &2, scope))
      {:ok, Repo.all(query)}
    end
  end

  defp filter_deliveries({:endpoint_id, id}, query, _scope) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> where(query, [d], d.endpoint_id == ^uuid)
      :error -> where(query, false)
    end
  end

  defp filter_deliveries({:status, status}, query, _scope)
       when status in [:pending, :succeeded, :failed],
       do: where(query, [d], d.status == ^status)

  defp filter_deliveries({:event_type, type}, query, _scope) when is_binary(type),
    do: where(query, [d, e], e.type == ^type)

  defp filter_deliveries({:since, %DateTime{} = since}, query, _scope),
    do: where(query, [d], d.inserted_at >= ^since)

  defp filter_deliveries({:after, id}, query, scope) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{inserted_at: at} <-
           Repo.one(
             from d in Delivery,
               where: d.id == ^uuid and d.account_id == ^scope.account.id,
               select: %{inserted_at: d.inserted_at}
           ) do
      where(
        query,
        [d],
        d.inserted_at < ^at or (d.inserted_at == ^at and d.id < ^uuid)
      )
    else
      _ -> where(query, false)
    end
  end

  defp filter_deliveries(_other, query, _scope), do: query

  @doc "One delivery with its event (body included), endpoint and attempts, oldest first."
  @spec get_delivery(Scope.t(), term()) ::
          {:ok, Delivery.t()} | {:error, :unauthorized | :not_found}
  def get_delivery(scope, id) do
    with :ok <- can_view(scope),
         {:ok, delivery} <- fetch_delivery(scope, id) do
      {:ok, Repo.preload(delivery, [:event, :endpoint, :attempts])}
    end
  end

  @doc """
  Queues one more attempt for a delivery now, whatever its status. It does
  not count toward the scheduled attempts, and a failure schedules nothing.
  Returns the delivery with its event and endpoint loaded.
  """
  @spec redeliver(Scope.t(), term()) ::
          {:ok, Delivery.t()} | {:error, :unauthorized | :not_found | :endpoint_disabled}
  def redeliver(scope, id) do
    manage(scope, fn ->
      with {:ok, delivery} <- fetch_delivery(scope, id),
           delivery = Repo.preload(delivery, [:event, :endpoint]),
           :ok <- check_enabled(delivery.endpoint) do
        enqueue!(%{"ids" => [delivery.id], "manual" => true})

        Audit.log(scope, "webhook_delivery.redelivered", {"webhook_delivery", delivery.id},
          metadata: %{"endpoint_id" => delivery.endpoint_id}
        )

        {:ok, delivery}
      end
    end)
  end

  ## Helpers

  @doc "Endpoints an account may have (`max_endpoints:` in config, default 20)."
  @spec max_endpoints() :: pos_integer()
  def max_endpoints do
    :goodbase_webhooks
    |> Application.get_env(GoodBase.Webhooks, [])
    |> Keyword.get(:max_endpoints, 20)
  end

  defp can_view(scope) do
    case Authorization.authorize(scope, "webhooks:view") do
      {:ok, _resolved} -> :ok
      {:error, _} -> {:error, :unauthorized}
    end
  end

  defp manage(scope, fun) do
    Authorization.permission_transaction(scope, "webhooks:manage", fn _resolved -> fun.() end)
  end

  # `manage/2` for the writes an impersonating admin may not make.
  defp manage_as_self(scope, fun) do
    with :ok <- refuse_impersonation(scope), do: manage(scope, fun)
  end

  defp refuse_impersonation(scope) do
    if Scope.impersonating?(scope), do: {:error, :unauthorized}, else: :ok
  end

  defp check_enabled(%Endpoint{enabled: true}), do: :ok
  defp check_enabled(_endpoint), do: {:error, :endpoint_disabled}

  defp fetch_endpoint(scope, id, opts \\ []) do
    with {:ok, uuid} <- cast_id(id) do
      query = from e in Endpoint, where: e.id == ^uuid and e.account_id == ^scope.account.id
      query = if opts[:lock], do: lock(query, "FOR UPDATE"), else: query

      case Repo.one(query) do
        nil -> {:error, :not_found}
        endpoint -> {:ok, endpoint}
      end
    end
  end

  defp fetch_delivery(scope, id) do
    with {:ok, uuid} <- cast_id(id) do
      case Repo.one(
             from d in Delivery, where: d.id == ^uuid and d.account_id == ^scope.account.id
           ) do
        nil -> {:error, :not_found}
        delivery -> {:ok, delivery}
      end
    end
  end

  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp audit(scope, action, endpoint, metadata \\ %{}) do
    Audit.log(scope, action, {"webhook_endpoint", endpoint.id}, metadata: metadata)
  end

  defp host(endpoint), do: URI.parse(endpoint.url).host
end
