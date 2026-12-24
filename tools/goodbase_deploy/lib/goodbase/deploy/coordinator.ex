defmodule GoodBase.Deploy.Coordinator do
  @moduledoc "The current object fences dispatches. A run object holds immutable identity and phase receipts."
  alias GoodBase.Deploy.{Config, Storage}
  @head "current.json"

  def recoverable_release(nil), do: nil
  def recoverable_release(head), do: head["release"] || head["previous_release"]

  def open(store, dispatch, t, resume) do
    {old, tag} = Storage.read(store, @head)
    previous = if old, do: Map.fetch!(old, "dispatch")
    d = if dispatch == :local && previous && resume, do: previous, else: order(dispatch, previous)
    number = d["number"]
    id = resume || deployment_id(d, t.environment)
    if !Config.name?(id), do: throw(:config)
    {record, version} = Storage.read(store, id <> ".json")
    active = recoverable_release(old)
    bound = if active && active["deployment_id"] == id, do: active
    if (resume || bound) && !record, do: throw(:missing)
    if bound && Map.take(record, Map.keys(bound)) != bound, do: throw(:storage)
    if resume && !bound && (!old || old["deployment_id"] != id), do: throw(:superseded)

    if dispatch != :local && previous && previous["number"] == number &&
         (old["deployment_id"] != id || old["resume"] != resume),
       do: throw(:superseded)

    if record && !bound && (!old || old["deployment_id"] != id), do: throw(:superseded)
    if !resume && record && record["generation"] != number, do: throw(:superseded)

    scope = %{"app" => t.app, "provider" => to_string(t.provider), "environment" => t.environment}
    if old && old["scope"] != scope, do: throw(:config)
    request = if resume, do: nil, else: %{"revision" => t.revision, "rollback" => t[:rollback]}

    if dispatch != :local && previous && previous["number"] == number && old["request"] != request,
      do: throw(:config)

    head = %{
      "dispatch" => d,
      "deployment_id" => id,
      "scope" => scope,
      "request" => request,
      "resume" => resume,
      "previous_release" => if(!bound, do: active),
      "release" => bound
    }

    fence = Storage.write(store, @head, tag, head)
    generation = if record, do: record["generation"], else: number
    intent = %{environment: t.environment, generation: generation, deployment_id: id}

    state = %{
      head: head,
      store: store,
      fence: fence,
      key: id <> ".json",
      version: version,
      intent: intent
    }

    if record do
      r = restore(record)
      if Map.take(r, Map.keys(intent)) != intent or generation > number, do: throw(:storage)

      pin_release(state, r)
      |> Map.merge(%{release: r, phase: record["phase"], receipts: record["receipts"]})
    else
      state
    end
  end

  defp pin_release(s, r) do
    if s.head["release"] do
      s
    else
      head = s.head |> Map.delete("previous_release") |> Map.put("release", r)
      %{s | head: head, fence: Storage.write(s.store, @head, s.fence, head)}
    end
  end

  defp order(:local, last),
    do: %{"workflow" => "local", "number" => if(last, do: last["number"] + 1, else: 1)}

  defp order(d, nil), do: d

  defp order(d, p) do
    cond do
      p["workflow"] != d["workflow"] or d["number"] < p["number"] -> throw(:superseded)
      d["number"] == p["number"] and d["id"] != p["id"] -> throw(:superseded)
      d["number"] > p["number"] and d["id"] == p["id"] -> throw(:superseded)
      d["number"] == p["number"] and d["attempt"] <= p["attempt"] -> throw(:locked)
      true -> d
    end
  end

  defp deployment_id(d, env) do
    Base.encode16(:crypto.hash(:sha256, JSON.encode!([d["workflow"], env, d["number"]])),
      case: :lower
    )
  end

  def prior(s, id) do
    if !Config.name?(id), do: throw(:config)
    {record, _} = Storage.read(s.store, id <> ".json")
    if !record, do: throw(:missing)
    r = restore(record)

    if r.environment != s.intent.environment or r.deployment_id != id or
         r.generation >= s.intent.generation,
       do: throw(:config)

    Map.take(r, Config.artifact())
  end

  defp restore(data) do
    r = Map.new(Config.fields(), fn k -> {k, Map.fetch!(data, to_string(k))} end)
    if !Config.artifact?(r) or !is_integer(r.generation) or r.generation < 1, do: throw(:storage)
    r
  end

  def current!(s) do
    if elem(Storage.read(s.store, @head), 1) != s.fence, do: throw(:superseded)
  end

  @doc "Adds the post-release setup evidence to the run object without changing its receipts."
  def record_setup(s, setup) do
    current!(s)
    data = Map.merge(s.release, %{phase: s.phase, receipts: s.receipts, setup: setup})
    %{s | version: Storage.write(s.store, s.key, s.version, data)}
  end

  def save(s, phase, receipts) do
    current!(s)
    data = Map.merge(s.release, %{phase: phase, receipts: receipts})
    version = Storage.write(s.store, s.key, s.version, data)
    pin_release(s, s.release) |> Map.merge(%{phase: phase, receipts: receipts, version: version})
  end
end
