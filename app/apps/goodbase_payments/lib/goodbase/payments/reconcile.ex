defmodule GoodBase.Payments.Reconcile do
  @moduledoc """
  Polls Stripe `GET /v2/core/events` over a rolling lookback window (default
  48 hours), chunking `types` at Stripe's 20-type limit and following
  `next_page_url` pagination, then feeds unseen events into
  `GoodBase.Payments.Stripe.WebhookHandler.handle_event/2`.
  """

  import Ecto.Query

  require Logger

  alias GoodBase.Payments
  alias GoodBase.Payments.{Stripe.WebhookHandler, Sync}
  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound.Endpoint, as: InboundEndpoint
  alias GoodBase.Webhooks.Inbound.Event, as: InboundEvent

  @max_types_per_request 20
  @default_lookback_hours 48

  @doc """
  Runs one reconciliation pass across all subscribed Stripe event types and
  sweeps any `:past_due` subscriptions whose grace window has expired.

  Options:
  - `:since` — `%DateTime{}` start of the lookback window (default 48h ago)
  - `:types` — list of Stripe thin event types to query (default subscribed types excluding ping)
  - `:provider` — `GoodBase.Payments.Provider` module override
  - `:skip_seen` — whether to skip event IDs already processed or pending in `inbound_webhook_events` (default `true`)
  """
  @spec run(keyword()) ::
          {:ok,
           %{processed: non_neg_integer(), skipped: non_neg_integer(), errors: non_neg_integer()}}
          | {:error, term()}
  def run(opts \\ []) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)

    since =
      Keyword.get_lazy(opts, :since, fn ->
        DateTime.add(DateTime.utc_now(), -@default_lookback_hours * 3600, :second)
      end)

    types =
      Keyword.get_lazy(opts, :types, fn ->
        WebhookHandler.subscribed_event_types() -- ["v2.core.event_destination.ping"]
      end)

    skip_seen? = Keyword.get(opts, :skip_seen, true)
    endpoint_ids = if skip_seen?, do: fetch_stripe_endpoint_ids(), else: []

    result =
      types
      |> Enum.chunk_every(@max_types_per_request)
      |> Enum.reduce_while({:ok, %{processed: 0, skipped: 0, errors: 0}}, fn chunk, {:ok, acc} ->
        case reconcile_chunk(provider, since, chunk, skip_seen?, endpoint_ids, opts, acc) do
          {:ok, updated} -> {:cont, {:ok, updated}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case result do
      {:ok, counts} ->
        _ = Sync.sweep_expired_past_due(opts)
        {:ok, counts}

      error ->
        error
    end
  end

  defp reconcile_chunk(provider, since, types, skip_seen?, endpoint_ids, opts, acc) do
    initial_params = [created_gte: since, types: types, limit: 100]
    paginate(provider, initial_params, skip_seen?, endpoint_ids, opts, acc)
  end

  defp paginate(provider, params, skip_seen?, endpoint_ids, opts, acc) do
    case provider.list_events(
           params,
           Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options])
         ) do
      {:ok, %{"data" => events} = page} when is_list(events) ->
        updated = process_events(events, skip_seen?, endpoint_ids, opts, acc)

        case page["next_page_url"] do
          next_url when is_binary(next_url) and next_url != "" ->
            paginate(
              provider,
              [next_page_url: next_url],
              skip_seen?,
              endpoint_ids,
              opts,
              updated
            )

          _ ->
            {:ok, updated}
        end

      {:ok, _other} ->
        {:ok, acc}

      {:error, reason} ->
        Logger.warning("GoodBase.Payments.Reconcile failed listing events: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp process_events(events, skip_seen?, endpoint_ids, opts, acc) do
    seen_ids = if skip_seen?, do: fetch_seen_ids(events, endpoint_ids), else: MapSet.new()

    Enum.reduce(events, acc, fn event, counts ->
      event_id = event["id"]

      if is_binary(event_id) and MapSet.member?(seen_ids, event_id) do
        %{counts | skipped: counts.skipped + 1}
      else
        apply_event(event, opts, counts)
      end
    end)
  end

  defp apply_event(event, opts, counts) do
    case WebhookHandler.handle_event(%{payload: event}, opts) do
      :ok ->
        %{counts | processed: counts.processed + 1}

      :ignore ->
        %{counts | skipped: counts.skipped + 1}

      {:error, :permanent, reason} ->
        Logger.warning(
          "GoodBase.Payments.Reconcile skipped permanent error for #{event["id"]}: #{inspect(reason)}"
        )

        %{counts | errors: counts.errors + 1}

      {:error, reason} ->
        Logger.warning(
          "GoodBase.Payments.Reconcile failed for #{event["id"]}: #{inspect(reason)}"
        )

        %{counts | errors: counts.errors + 1}
    end
  end

  defp fetch_stripe_endpoint_ids do
    from(ep in InboundEndpoint,
      where: ep.handler == "stripe",
      select: ep.id
    )
    |> Repo.all()
  end

  defp fetch_seen_ids(_events, []), do: MapSet.new()

  defp fetch_seen_ids(events, endpoint_ids) do
    ids =
      events
      |> Enum.map(& &1["id"])
      |> Enum.filter(&is_binary/1)

    case ids do
      [] ->
        MapSet.new()

      list ->
        from(e in InboundEvent,
          where:
            e.endpoint_id in ^endpoint_ids and
              e.external_id in ^list and
              e.status != :failed,
          select: e.external_id
        )
        |> Repo.all()
        |> MapSet.new()
    end
  end
end
