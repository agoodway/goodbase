defmodule GoodBase.Notifications.PushDevices do
  @moduledoc "User-owned APNs installations. Registration is independent of account selection."
  import Ecto.Query

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Notifications.{APNs, Notification, PushDevice}
  alias GoodBase.Repo

  @lease_days 7

  @doc "Renews a registration. Neither a live installation nor a live token can change owners."
  @spec register(Scope.t(), String.t(), term()) ::
          :ok | {:error, :not_found | :conflict | {:invalid, :installation_id | :token}}
  def register(%Scope{user: %User{id: user_id}, impersonator: nil}, installation_id, token) do
    with {:ok, id} <- parse_id(installation_id),
         {:ok, token} <- parse_token(token),
         {:ok, config} <- APNs.config(),
         device = %PushDevice{
           installation_id: id,
           user_id: user_id,
           token: token,
           environment: config[:environment],
           topic: config[:topic],
           updated_at: DateTime.utc_now()
         },
         {:ok, _} <- Repo.transact(fn -> register_device(device) end) do
      :ok
    end
  end

  defp register_device(device) do
    # Delete expired matches in the upsert transaction. PostgreSQL rechecks
    # the cutoff if a concurrent check-in updated the row while we waited.
    from(d in PushDevice,
      where:
        d.installation_id == ^device.installation_id or
          (d.topic == ^device.topic and d.environment == ^device.environment and
             d.token == ^device.token),
      where:
        d.updated_at <= ^cutoff() or
          (d.user_id == ^device.user_id and d.installation_id != ^device.installation_id)
    )
    |> Repo.delete_all(log: false)

    replace =
      from d in PushDevice,
        where: d.user_id == ^device.user_id,
        update: [
          set: [
            token: ^device.token,
            topic: ^device.topic,
            environment: ^device.environment,
            updated_at:
              fragment(
                "greatest(? + interval '1 microsecond', ?)",
                d.updated_at,
                ^device.updated_at
              )
          ]
        ]

    changeset =
      device
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.unique_constraint([:topic, :environment, :token])

    case Repo.insert(changeset,
           on_conflict: replace,
           conflict_target: :installation_id,
           stale_error_field: :installation_id,
           log: false
         ) do
      {:ok, device} -> {:ok, device}
      {:error, _} -> {:error, :conflict}
    end
  end

  @doc "Forgets only this user's installation, including while APNs is disabled."
  @spec unregister(Scope.t(), String.t()) :: :ok | {:error, {:invalid, :installation_id}}
  def unregister(%Scope{user: %User{id: user_id}, impersonator: nil}, installation_id) do
    with {:ok, id} <- parse_id(installation_id) do
      Repo.delete_all(
        from d in PushDevice, where: d.user_id == ^user_id and d.installation_id == ^id
      )

      :ok
    end
  end

  defp live(config) do
    from d in PushDevice,
      where: d.topic == ^config[:topic] and d.environment == ^config[:environment],
      where: d.updated_at > ^cutoff()
  end

  @doc "Live registrations in this environment that predate the notification."
  @spec targets_query(Notification.t(), keyword()) :: Ecto.Query.t()
  def targets_query(notification, config) do
    from d in live(config),
      where: d.user_id == ^notification.user_id and d.inserted_at <= ^notification.inserted_at
  end

  @doc "One bounded page of installation IDs per notification, without loading tokens."
  @spec target_pages([String.t()], keyword(), String.t() | nil, pos_integer()) ::
          %{String.t() => [String.t()]}
  def target_pages(ids, config, cursor, limit) do
    page =
      from d in live(config),
        where: d.user_id == parent_as(:notification).user_id,
        where: d.inserted_at <= parent_as(:notification).inserted_at,
        order_by: d.installation_id,
        limit: ^limit,
        select: %{installation_id: d.installation_id}

    page = if cursor, do: from(d in page, where: d.installation_id > ^cursor), else: page

    from(n in Notification,
      as: :notification,
      join: u in assoc(n, :user),
      inner_lateral_join: d in subquery(page),
      on: true,
      where: n.id in ^ids and is_nil(n.read_at) and not is_nil(n.account_id),
      where:
        n.inserted_at > ^DateTime.add(DateTime.utc_now(), -1, :hour) and
          not is_nil(u.confirmed_at),
      order_by: [n.id, d.installation_id],
      select: {n.id, d.installation_id}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp cutoff, do: DateTime.add(DateTime.utc_now(), -@lease_days, :day)

  @doc "Removes one batch of expired registrations, skipping concurrent check-ins."
  @spec prune_expired(pos_integer()) :: non_neg_integer()
  def prune_expired(limit) do
    expired = from d in PushDevice, where: d.updated_at <= ^cutoff()

    batch =
      from d in expired,
        order_by: [d.updated_at, d.installation_id],
        limit: ^limit,
        lock: "FOR UPDATE SKIP LOCKED",
        select: d.installation_id

    {count, _} = Repo.delete_all(from d in expired, where: d.installation_id in subquery(batch))
    count
  end

  @doc "Whether the same registration checked in again during an APNs request."
  @spec renewed?(PushDevice.t()) :: boolean()
  def renewed?(device) do
    Repo.exists?(
      from d in PushDevice,
        where: d.installation_id == ^device.installation_id and d.user_id == ^device.user_id,
        where: d.inserted_at == ^device.inserted_at and d.updated_at > ^device.updated_at
    )
  end

  @doc "Discards an invalid registration unless the device checked in again during the send."
  @spec invalidate(PushDevice.t()) :: :ok
  def invalidate(device) do
    Repo.delete_all(
      from d in PushDevice,
        where: d.installation_id == ^device.installation_id and d.user_id == ^device.user_id,
        where: d.updated_at == ^device.updated_at
    )

    :ok
  end

  defp parse_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} when byte_size(id) == 36 -> {:ok, uuid}
      _ -> {:error, {:invalid, :installation_id}}
    end
  end

  defp parse_token(token) when is_binary(token) and byte_size(token) in 32..1024 do
    case Base.decode16(token, case: :mixed) do
      {:ok, bytes} -> {:ok, Base.encode16(bytes, case: :lower)}
      :error -> {:error, {:invalid, :token}}
    end
  end

  defp parse_token(_), do: {:error, {:invalid, :token}}
end
