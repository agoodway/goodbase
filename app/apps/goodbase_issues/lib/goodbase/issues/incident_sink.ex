defmodule GoodBase.Issues.IncidentSink do
  @moduledoc """
  Local occurrence adapter for an authorized incident caller. The caller owns
  the sealed-row lock, authorization, link, expiry and audit transaction.
  Private receipts only deduplicate local writes and confirm exact scope.
  """

  alias GoodBase.Issues.{Config, Event, FailureRef, LocalWriter}
  alias GoodBase.Repo

  @opts [log: false, telemetry_event: nil]
  @typep tenant :: FailureRef.tenant()
  @typep link ::
           {:linked, Ecto.UUID.t()} | :unavailable | :pending | :unmatched | :failed | :removed

  @doc "Reports local modes only while the writer and migration are present."
  @spec capabilities(tenant()) :: [:existing | :local_performance] | :unavailable
  def capabilities(tenant) do
    cond do
      not FailureRef.tenant?(tenant) -> :unavailable
      not Config.local_enabled?() or is_nil(Process.whereis(LocalWriter)) -> :unavailable
      not migrated?() -> :unavailable
      FailureRef.available?(tenant) -> [:existing, :local_performance]
      true -> [:local_performance]
    end
  catch
    _, _ -> :unavailable
  end

  defp migrated? do
    %{rows: [[ready]]} =
      Repo.query!(
        """
        SELECT to_regclass('issues_occurrences') IS NOT NULL
           AND to_regclass('issues_errors') IS NOT NULL
           AND to_regclass('issues_incident_receipts') IS NOT NULL
           AND to_regclass('issues_failure_refs') IS NOT NULL
        """,
        [],
        @opts
      )

    ready
  end

  @doc "Reclaims expired keys even if the trusted provider has been disabled."
  @spec prune_expired() :: :ok
  def prune_expired do
    if migrated?() do
      Repo.query!(
        "DELETE FROM issues_failure_refs WHERE expires_at <= statement_timestamp()",
        [],
        @opts
      )

      Repo.query!(
        "DELETE FROM issues_incident_receipts WHERE expires_at <= statement_timestamp()",
        [],
        @opts
      )
    end

    :ok
  end

  @doc "Attaches once per incident inside the caller's transaction."
  @spec attach(tenant(), map()) :: link()
  def attach(
        tenant,
        %{incident_id: id, rule_id: rule, triggered_at: at, target: {mode, value}} = request
      )
      when map_size(request) == 4 do
    cond do
      not Repo.in_transaction?() -> :failed
      not valid_request?(id, rule, at, mode, value) -> :failed
      not supported?(tenant, mode) -> :unavailable
      true -> attach_once(tenant, request, mode == :local_performance)
    end
  end

  def attach(_, _), do: :failed

  defp supported?(tenant, mode) do
    modes = capabilities(tenant)
    is_list(modes) and mode in modes
  end

  defp valid_request?(id, rule, at, mode, value) do
    incident?(id) and FailureRef.label?(rule) and utc?(at) and
      case mode do
        :local_performance -> FailureRef.label?(value)
        :existing -> is_binary(FailureRef.digest(value))
        _ -> false
      end
  end

  defp incident?(id), do: FailureRef.id?(id, "inc_") or FailureRef.uuid?(id)

  defp utc?(%DateTime{
         time_zone: "Etc/UTC",
         utc_offset: 0,
         std_offset: 0,
         calendar: Calendar.ISO,
         year: y,
         month: m,
         day: d,
         hour: h,
         minute: min,
         second: sec,
         microsecond: {us, precision}
       })
       when y in 1..9999 and m in 1..12 and d in 1..31 and h in 0..23 and min in 0..59 and
              sec in 0..59 and us in 0..999_999 and precision in 0..6,
       do: Calendar.ISO.valid_date?(y, m, d)

  defp utc?(_), do: false

  defp attach_once(tenant, request, performance?) do
    key = :crypto.hash(:sha256, request.incident_id)
    params = [tenant.deployment, Ecto.UUID.dump!(tenant.account_id), key]

    identity =
      {request.incident_id, request.rule_id, DateTime.to_unix(request.triggered_at, :microsecond),
       request.target}

    request_key = :crypto.hash(:sha256, :erlang.term_to_binary(identity, [:deterministic]))

    <<lock::signed-32, _::binary>> = key
    Repo.query!("SELECT pg_advisory_xact_lock(61318, $1)", [lock], @opts)

    receipt =
      Repo.query!(
        """
        SELECT occurrence_id, request_key FROM issues_incident_receipts
        WHERE deployment = $1 AND account_id = $2 AND incident_key = $3
        """,
        params,
        @opts
      )

    case receipt.rows do
      [] -> deliver(tenant, request, performance?, params ++ [request_key])
      [[nil, _]] -> :removed
      [[id, ^request_key]] -> status(tenant, request.incident_id, Ecto.UUID.load!(id))
      _ -> :unmatched
    end
  rescue
    _ -> Repo.rollback(:failed)
  end

  defp deliver(tenant, request, performance?, params) do
    with {:linked, id} <- occurrence(tenant, request) do
      Repo.query!(
        """
        INSERT INTO issues_incident_receipts
          (deployment, account_id, incident_key, request_key, occurrence_id, performance)
        VALUES ($1, $2, $3, $4, $5, $6)
        """,
        params ++ [Ecto.UUID.dump!(id), performance?],
        @opts
      )

      {:linked, id}
    end
  end

  defp occurrence(tenant, %{target: {:existing, failure}}) do
    with {:linked, id} <- FailureRef.lookup(tenant, FailureRef.digest(failure)) do
      case Repo.query!(
             """
             SELECT 1 FROM issues_occurrences o WHERE o.id = $1 AND o.account_id = $2
               AND NOT EXISTS (SELECT FROM issues_incident_receipts WHERE occurrence_id = o.id)
             FOR SHARE
             """,
             [Ecto.UUID.dump!(id), Ecto.UUID.dump!(tenant.account_id)],
             @opts
           ) do
        %{rows: [[1]]} -> {:linked, id}
        _ -> :unmatched
      end
    end
  end

  defp occurrence(tenant, %{target: {:local_performance, action}} = request) do
    fingerprint =
      ["slow-liveview-v1", tenant.deployment, tenant.account_id, request.rule_id, action]
      |> Enum.join("|")
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    {_, occurrence} =
      LocalWriter.record!(%Event{
        source: "server",
        kind: "RuntimeSlowLiveView",
        reason: "LiveView event exceeded the configured duration threshold",
        account_id: tenant.account_id,
        occurred_at: request.triggered_at,
        fingerprint: fingerprint
      })

    {:linked, occurrence.id}
  end

  @doc "Confirms that the linked occurrence still exists for this exact incident."
  @spec status(tenant(), binary(), binary()) :: link()
  def status(tenant, incident_id, occurrence_id) do
    if incident?(incident_id) and FailureRef.uuid?(occurrence_id) do
      Map.get(statuses(tenant, [{incident_id, occurrence_id}]), incident_id, :unavailable)
    else
      :removed
    end
  end

  @doc "Revalidate a bounded page of exact incident and occurrence pairs in one query."
  @spec statuses(tenant(), [{binary(), binary()}]) :: %{optional(binary()) => link()}
  def statuses(tenant, pairs) when length(pairs) in 1..25 do
    with modes when is_list(modes) <- capabilities(tenant),
         true <- Enum.all?(pairs, fn {key, id} -> incident?(key) and FailureRef.uuid?(id) end) do
      ids = Enum.map(pairs, fn {_, id} -> Ecto.UUID.dump!(id) end)
      results = receipts(tenant, ids, modes)

      Map.new(pairs, fn {incident, id} ->
        key = :crypto.hash(:sha256, incident)

        {incident, match_receipt(results[id], key, id)}
      end)
    else
      _ -> %{}
    end
  catch
    _, _ -> %{}
  end

  defp match_receipt({key, :ok}, key, id), do: {:linked, id}
  defp match_receipt({key, :unavailable}, key, _), do: :unavailable
  defp match_receipt(_, _, _), do: :removed

  @doc "Confirms scope only. The caller still has to authorize and find a live link."
  @spec reverse_lookup(tenant(), binary()) :: :ok | :not_found | :unavailable
  def reverse_lookup(tenant, id) do
    with modes when is_list(modes) <- capabilities(tenant),
         true <- FailureRef.uuid?(id),
         {_, status} <- receipts(tenant, [Ecto.UUID.dump!(id)], modes)[id] do
      status
    else
      :unavailable -> :unavailable
      _ -> :not_found
    end
  catch
    _, _ -> :unavailable
  end

  defp receipts(tenant, ids, modes) do
    result =
      Repo.query!(
        """
        SELECT r.occurrence_id, r.incident_key, r.performance FROM issues_incident_receipts r
        JOIN issues_occurrences o ON o.id = r.occurrence_id AND o.account_id = r.account_id
        WHERE r.deployment = $1 AND r.account_id = $2 AND r.occurrence_id = ANY($3::uuid[])
          AND r.expires_at > clock_timestamp()
        """,
        [tenant.deployment, Ecto.UUID.dump!(tenant.account_id), ids],
        @opts
      )

    Map.new(result.rows, fn [id, key, performance] ->
      mode = if performance, do: :local_performance, else: :existing
      {Ecto.UUID.load!(id), {key, if(mode in modes, do: :ok, else: :unavailable)}}
    end)
  end
end
