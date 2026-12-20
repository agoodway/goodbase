defmodule GoodBase.Notifications.Channels.Push do
  @moduledoc "Immediate APNs alerts for the recipient's installations, independent of the inbox."
  @behaviour GoodBase.Notifications.Channel

  import Ecto.Query

  alias GoodBase.Notifications

  alias GoodBase.Notifications.{
    APNs,
    Catalog,
    Emails,
    Notification,
    PushDelivery,
    PushDevices,
    PushJob
  }

  alias GoodBase.Repo

  @impl true
  def key, do: :push
  @impl true
  def label, do: "Push"
  @impl true
  def allowed_deliveries, do: [:immediate, :off]

  @impl true
  def deliver(%{read_at: nil, account_id: account_id} = n, user, _rendered, _opts)
      when not is_nil(account_id) and not is_nil(user.confirmed_at),
      do: deliver_batch([n.id])

  def deliver(_, _, _, _), do: :ok

  @doc "Hands off push without loading scopes or rendering in the delivery job."
  @spec deliver_batch([String.t()]) :: :ok
  def deliver_batch(ids) do
    case APNs.config() do
      {:ok, config} -> PushJob.enqueue(ids, config)
      {:error, :not_found} -> :ok
    end
  end

  @doc "Rechecks access and preferences before a single installation's send."
  @spec send_alert(Notification.t(), String.t(), keyword()) :: :ok | :retry
  def send_alert(notification, installation_id, config) do
    target =
      from d in PushDevices.targets_query(notification, config),
        where: d.installation_id == ^installation_id

    with true <- Repo.exists?(target),
         n = Repo.preload(notification, [:user, :account]),
         true <- not is_nil(n.user.confirmed_at) and not is_nil(n.account_id),
         {:ok, scope} <- Emails.eligible_scope(n),
         {:ok, kind} <- Catalog.fetch(n.kind),
         true <- enabled?(n, kind) do
      rendered = Notifications.render(n, scope)
      send_once(n, installation_id, payload(n, kind, rendered.path), config)
    else
      _ -> :ok
    end
  end

  defp enabled?(n, kind) do
    deliveries = Notifications.effective_deliveries(n.account_id, [n.user_id], kind)
    deliveries[n.user_id][:push] == :immediate
  end

  defp payload(n, kind, path) do
    # Rendered inbox previews can include addresses, ticket text or webhook URLs.
    alert = %{title: n.account.name, body: kind.label}

    data = %{
      aps: %{alert: alert, sound: "default"},
      notification_id: n.id,
      account_id: n.account_id,
      account_slug: n.account.slug,
      path: path
    }

    if byte_size(Jason.encode!(data)) <= 4096,
      do: data,
      else: %{data | aps: %{alert: "New notification", sound: "default"}, path: nil}
  end

  defp send_once(n, installation_id, payload, config) do
    deadline = DateTime.add(DateTime.utc_now(), 60)

    delivery =
      from d in PushDelivery,
        where: d.notification_id == ^n.id and d.installation_id == ^installation_id

    if claim(installation_id, n.id, deadline) do
      lease = from d in delivery, where: d.lease_until == ^deadline
      # Resolve the current token after claiming: a concurrent renewal must
      # neither cancel the alert nor send it to a stale registration.
      device = Repo.get(PushDevices.targets_query(n, config), installation_id)
      outcome = if device, do: APNs.deliver(device, payload, config), else: :skipped
      finish(outcome, lease, device)
    else
      # A concurrent send might still fail.
      if Repo.exists?(from d in delivery, where: not is_nil(d.lease_until)), do: :retry, else: :ok
    end
  end

  defp finish(outcome, lease, device) when outcome in [:invalid_token, :stale_rejection] do
    if outcome == :invalid_token, do: PushDevices.invalidate(device)
    result = if PushDevices.renewed?(device), do: :retry, else: :ok
    finish(result, lease, device)
  end

  defp finish(:retry, lease, _device) do
    Repo.update_all(lease, set: [lease_until: DateTime.utc_now()])
    :retry
  end

  defp finish(_outcome, lease, _device) do
    Repo.update_all(lease, set: [lease_until: nil])
    :ok
  end

  defp claim(installation_id, id, deadline) do
    targets =
      from n in Notification,
        where: n.id == ^id and is_nil(n.read_at),
        select: %{
          notification_id: n.id,
          installation_id: type(^installation_id, :binary_id),
          lease_until: type(^deadline, :utc_datetime_usec)
        }

    reclaim =
      from d in PushDelivery,
        where: d.lease_until < ^DateTime.utc_now(),
        update: [set: [lease_until: ^deadline]]

    {count, _} =
      Repo.insert_all(PushDelivery, targets,
        on_conflict: reclaim,
        conflict_target: [:notification_id, :installation_id]
      )

    count == 1
  end
end
