defmodule GoodBase.Notifications.PushJob do
  @moduledoc """
  Sends one alert to one installation. Large device lists continue on this
  queue in pages; neither tokens nor rendered payloads go into PgFlow.
  """
  use PgFlow.Job

  import Ecto.Query

  alias GoodBase.Notifications.{APNs, Notification, PushDevices}
  alias GoodBase.Notifications.Channels.Push
  alias GoodBase.PgFlow.Telemetry, as: JobTelemetry
  alias GoodBase.Repo

  @page_size 16
  @job queue: :notification_push, max_attempts: 5, base_delay: 30, timeout: 45

  perform do
    fn input, ctx -> JobTelemetry.perform(__MODULE__, ctx, fn -> run(input) end) end
  end

  @doc "Commits the batch's push markers and first pages of send jobs together."
  @spec enqueue([String.t()], keyword()) :: :ok
  def enqueue([], _config), do: :ok
  def enqueue(ids, config), do: enqueue_pages(ids, config, nil)

  defp enqueue_pages(ids, config, cursor) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        ids = if cursor, do: ids, else: claim_batch(ids)

        ids
        |> PushDevices.target_pages(config, cursor, @page_size + 1)
        |> Enum.each(fn {id, installations} -> enqueue_sends(id, installations) end)
      end)

    :ok
  end

  defp claim_batch(ids) do
    sent = %{"push" => "sent"}

    {_, claimed} =
      from(n in Notification,
        where: n.id in ^ids and n.channels["push"] == "immediate",
        update: [set: [channels: fragment("? || ?", n.channels, type(^sent, :map))]],
        select: n.id
      )
      |> Repo.update_all([])

    claimed
  end

  defp enqueue_sends(notification_id, ids) do
    {batch, rest} = Enum.split(ids, @page_size)

    Enum.each(batch, fn id ->
      enqueue!(%{"notification_id" => notification_id, "installation_id" => id})
    end)

    if rest != [],
      do: enqueue!(%{"notification_id" => notification_id, "after" => List.last(batch)})
  end

  defp enqueue!(input) do
    {:ok, _} = JobTelemetry.enqueue(__MODULE__, input)
  end

  @doc "Processes a page or one send. A busy lease or transient failure retries only that send."
  @spec run(map()) :: map()
  def run(%{"notification_id" => id} = input) do
    with {:ok, config} <- APNs.config(),
         %Notification{read_at: nil, channels: %{"push" => _}} = n <- Repo.get(Notification, id),
         true <- DateTime.diff(DateTime.utc_now(), n.inserted_at) < 3600 do
      case dispatch(input, n, config) do
        :retry -> raise "push delivery failed: 1 to retry"
        :ok -> %{"outcome" => "ok"}
      end
    else
      _ -> %{"outcome" => "skipped"}
    end
  end

  defp dispatch(%{"after" => cursor}, n, config), do: enqueue_pages([n.id], config, cursor)
  defp dispatch(%{"installation_id" => id}, n, config), do: Push.send_alert(n, id, config)
end
