defmodule GoodBase.Runtime.Production.EventBuffer.Reader do
  @moduledoc """
  Internal sealed snapshots for HISTORY. The caller signs the returned
  keyset, runs the reducer before trimming detail, and audits delivery.
  """

  alias GoodBase.Runtime.Production.EventBuffer.{Admission, Ring}
  alias GoodBase.Runtime.Production.{Fields, TenantGrant}

  @doc "Check the grant against the writer generation before selecting a sealed page or detail."
  def read(ring, state, grant, query) do
    time = %{mono: state.clock.(), utc: state.utc.(), pin: state.pin}
    binding = grant.binding

    with true <- grant.actor in [:human, :agent],
         true <-
           binding.runtime_id == state.runtime_id and binding.deployment == state.pin.deployment,
         true <- grant.policy === state.pin,
         true <-
           DateTime.compare(grant.issued_at, time.utc) != :gt and
             DateTime.before?(time.utc, grant.expires_at) do
      fetch(query, binding.operation, ring, grant, time)
    else
      _ -> {:error, :not_found}
    end
  rescue
    _ -> {:error, :not_found}
  end

  defp fetch({:list, opts}, :observations, ring, grant, time) do
    limit = Map.get(opts, :limit, 10)
    action = Map.get(opts, :action)
    as_of = Map.get(opts, :as_of, ring.watermark)
    before = Map.get(opts, :before)

    if filters?(opts, limit, action) and cursor?(opts, ring) do
      page =
        ring.roots
        |> Map.values()
        |> Enum.filter(&matches?(&1, action, as_of, before))
        |> Enum.filter(&visible?(&1, ring, grant, time))
        |> Enum.sort_by(&key/1, :desc)

      {cuts, more} = Enum.split(page, limit)
      next = if more != [], do: %{before: key(List.last(cuts)), as_of: as_of}

      {:ok,
       %{
         observations: Enum.map(cuts, &summary(&1, ring)),
         next: next,
         epoch: ring.handle.epoch,
         losses: Admission.losses(ring.handle)
       }}
    else
      {:error, :invalid_request}
    end
  end

  defp fetch({:get, id, expected}, :observation, ring, grant, time) do
    with {_, cut} <- Enum.find(ring.roots, fn {_, cut} -> cut.id == id end),
         true <- visible?(cut, ring, grant, time) do
      if is_nil(expected) or expected == cut.revision do
        {:ok, Map.put(summary(cut, ring), :events, Ring.events(ring, cut))}
      else
        {:error, :snapshot_changed}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch(_, _, _, _, _), do: {:error, :not_found}

  defp filters?(opts, limit, action) do
    map_size(Map.drop(opts, [:limit, :action, :before, :as_of])) == 0 and
      limit in 1..25 and (is_nil(action) or Fields.label?(action))
  end

  defp cursor?(%{before: {at, id}, as_of: as_of}, ring) do
    "ep_" <> epoch = ring.handle.epoch

    as_of in 1..ring.watermark and is_binary(at) and byte_size(at) == 27 and
      Fields.id?(id, "obs_" <> epoch <> "_")
  end

  defp cursor?(opts, _), do: not Map.has_key?(opts, :before) and not Map.has_key?(opts, :as_of)

  defp key(cut), do: {cut.at, cut.id}

  defp matches?(cut, action, as_of, before) do
    cut.revision != nil and cut.watermark <= as_of and
      (is_nil(action) or cut.action == action) and (is_nil(before) or key(cut) < before)
  end

  defp visible?(cut, ring, grant, time) do
    remaining = cut.expires - time.mono

    header = %{
      kind: :observation,
      id: cut.id,
      account_id: ring.handle.account_id,
      deployment: ring.handle.deployment,
      runtime_id: ring.handle.runtime_id,
      state: :sealed,
      projection: "prod-v1",
      expires_at: DateTime.add(time.utc, remaining, :microsecond)
    }

    cut.revision != nil and TenantGrant.visible(grant, time.pin, cut.id, header, time.utc) == :ok
  end

  defp summary(cut, ring) do
    %{
      observation_id: cut.id,
      revision: cut.revision,
      epoch: ring.handle.epoch,
      runtime_id: ring.handle.runtime_id,
      root_id: cut.root,
      root_event_id: cut.start_id,
      action: if(cut.action != "other", do: cut.action),
      kind: cut.kind,
      at: cut.at,
      terminal: cut.terminal,
      start_us: cut.start_us,
      seal_us: cut.deadline,
      expires_us: cut.expires,
      coverage:
        Map.merge(cut.losses, %{
          evicted: cut.removed,
          equality: :disabled,
          trace: :disabled,
          db: :unverified,
          liveview: :unverified
        })
    }
  end
end
