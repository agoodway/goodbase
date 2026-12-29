defmodule GoodBase.Deploy.Runner do
  @moduledoc "Ordered, resumable deployment under the configured coordinator."
  alias GoodBase.Deploy.{Config, Coordinator, Setup, Storage}

  def deploy(adapter, target), do: execute(adapter, target, nil)
  def resume(adapter, target, id) when is_binary(id), do: execute(adapter, target, id)
  def resume(_, _, _), do: {:error, :config}

  @doc "Read the current pinned deployment without issuing or advancing any intent."
  def current_status(adapter, target, verify?) do
    Storage.locked(target, fn store ->
      with {%{"scope" => scope} = head, fence} <- Storage.read(store, "current.json"),
           %{"deployment_id" => id} = pinned <- Coordinator.recoverable_release(head),
           true <-
             scope == %{
               "app" => target.app,
               "provider" => to_string(target.provider),
               "environment" => target.environment
             },
           true <- Config.name?(id) and pinned["deployment_id"] == id,
           {record, _} when is_map(record) <- Storage.read(store, id <> ".json"),
           true <- Map.take(record, Map.keys(pinned)) == pinned do
        r = Map.new(Config.fields(), fn k -> {k, Map.fetch!(pinned, to_string(k))} end)
        unless Config.artifact?(r), do: throw(:storage)

        report =
          Map.merge(r, %{
            receipts: record["receipts"],
            in_flight: record["phase"],
            setup: record["setup"]
          })

        if verify? do
          with {:ok, obs} <- adapter.status(Map.put(target, :release, r)),
               true <- healthy?(obs, r) and obs[:postdeploy] == :ok,
               true <- elem(Storage.read(store, "current.json"), 1) == fence do
            {:ok, Map.put(report, :verified, true)}
          else
            _ -> {:error, :unverified}
          end
        else
          {:ok, report}
        end
      else
        {nil, _} -> {:error, :missing}
        _ -> {:error, :storage}
      end
    end)
  rescue
    _ -> {:error, :storage}
  catch
    _, _ -> {:error, :storage}
  end

  defp execute(a, t, id) do
    if !Config.valid?(t) or (t[:rollback] != nil and !Config.name?(t.rollback)),
      do: throw(:config)

    locked =
      Storage.locked(t, fn store ->
        steps =
          case {t.provider, a.migration_mode()} do
            {:fly, :provider} -> [:rollout, :await_ready, :postdeploy]
            {:ssh, :explicit} -> [:migrate, :rollout, :await_ready, :postdeploy]
            _ -> throw(:config)
          end

        s = Coordinator.open(store, t, id)
        state = if s[:release], do: s, else: prepare(a, t, s)
        report(t, %{event: :pinned, release: state.release})
        {run_pinned(a, t, id, s, state, steps), state.release}
      end)

    # Reported only after the lock is released, so the reporter can read status.
    case locked do
      {{_, _} = result, release} ->
        code = if match?({:ok, _}, result), do: :ok, else: elem(result, 1)
        report(t, %{event: :finished, release: release, result: code})
        result

      error ->
        error
    end
  catch
    kind, reason -> failure(kind, reason)
  end

  # Failures after pinning are mapped here, inside the lock, so execute still
  # knows which release to report as finished.
  defp run_pinned(a, t, id, s, state, steps) do
    target = Map.put(t, :release, state.release)

    # Fleet composition and termination windows can change between attempts.
    :ok = invoke(state, target, fn -> a.preflight(target, state.release) end)

    if s[:release], do: verify_resumed_post_rollout!(a, target, s, steps)

    done = Enum.reduce(steps, state, &step(a, target, &2, &1, not is_nil(id)))
    obs = status(a, target, done)
    if !healthy?(obs, done.release) or obs[:postdeploy] != :ok, do: throw(:unverified)
    Coordinator.current!(done)

    if setup_check(a, target, done)["status"] == "failed",
      do: {:error, :setup},
      else: {:ok, done.release}
  catch
    kind, reason -> failure(kind, reason)
  end

  @errors [
    :locked,
    :missing,
    :storage,
    :superseded,
    :config,
    :busy,
    :blocked,
    :stale,
    :unknown,
    :missing_image,
    :failed,
    :unverified,
    :incompatible
  ]

  defp failure(:error, _), do: {:error, :storage}
  defp failure(:throw, reason) when reason in @errors, do: {:error, reason}
  defp failure(_, _), do: {:error, :failed}

  defp report(t, event), do: if(f = t[:report], do: safely(fn -> f.(event) end, :ok))

  # Runs only after postdeploy succeeded and the fleet verified. Nothing here
  # throws: only a strict-mode result changes the outcome, and a failed
  # evidence write or report callback leaves the verified release in place.
  defp setup_check(a, t, s) do
    output =
      if Code.ensure_loaded?(a) and function_exported?(a, :setup_check, 2) do
        safely(fn -> a.setup_check(t, s.release) end, {:error, :unknown})
      else
        :unsupported
      end

    setup = Setup.result(output)

    setup =
      safely(
        fn -> Coordinator.record_setup(s, setup) && setup end,
        Map.merge(setup, %{
          "stored" => false,
          "summary" => setup["summary"] <> " Setup evidence was not saved."
        })
      )

    if report = t[:report_setup], do: safely(fn -> report.(setup) end, :ok)
    setup
  end

  defp safely(f, fallback) do
    f.()
  catch
    _, _ -> fallback
  end

  defp verify_resumed_post_rollout!(a, target, s, steps) do
    check_receipts!(s, steps)
    if "rollout" in s.receipts, do: status(a, target, s)

    if "await_ready" in s.receipts and "postdeploy" not in s.receipts do
      :ok = invoke(s, target, fn -> a.await_ready(target, s.release) end)
    end
  end

  defp check_receipts!(s, steps) do
    names = Enum.map(steps, &to_string/1)

    if !is_list(s.receipts) or !List.starts_with?(names, s.receipts) or
         (s.phase != nil and s.phase != Enum.at(names, length(s.receipts))),
       do: throw(:storage)
  end

  defp prepare(a, t, s) do
    prior = if t[:rollback], do: Coordinator.prior(s, t.rollback)
    input = Map.merge(t, %{intent: s.intent, prior: prior})
    {:ok, artifact} = invoke(s, t, fn -> a.prepare(input) end)
    pinned = Map.take(artifact, Config.artifact())
    if !Config.artifact?(pinned), do: throw(:config)

    if prior do
      if pinned != prior or artifact[:compatible] != true, do: throw(:incompatible)
    else
      if pinned.revision != t.revision, do: throw(:config)
    end

    Coordinator.save(Map.put(s, :release, Map.merge(pinned, s.intent)), nil, [])
  end

  defp step(a, t, s, phase, resuming?) do
    key = Atom.to_string(phase)

    cond do
      key in s.receipts ->
        s

      s.phase == key ->
        recover(a, t, s, phase, resuming?)

      s.phase != nil ->
        throw(:storage)

      phase == :await_ready ->
        :ok = invoke(s, t, fn -> a.await_ready(t, s.release) end)
        complete(s, key)

      true ->
        pending = Coordinator.save(s, key, s.receipts)

        result =
          try do
            invoke(pending, t, fn ->
              if phase == :rollout, do: a.rollout(t, s.release), else: a.run(t, s.release, phase)
            end)
          catch
            :throw, :unknown ->
              :unknown

            :throw, reason
            when reason in [:busy, :failed, :blocked, :stale, :missing_image, :incompatible] ->
              Coordinator.save(pending, nil, s.receipts)
              throw(reason)
          end

        case result do
          :ok -> complete(pending, key)
          :unknown -> recover(a, t, pending, phase, false)
        end
    end
  end

  defp complete(s, key), do: Coordinator.save(s, nil, s.receipts ++ [key])

  defp recover(a, t, s, phase, resuming?) do
    obs = status(a, t, s)
    if obs[:release] != s.release, do: throw(:unknown)

    case obs[phase] do
      :ok ->
        complete(s, s.phase)

      :not_started ->
        Coordinator.save(s, nil, s.receipts)
        throw(:unknown)

      :pending when phase == :postdeploy ->
        cleared = Coordinator.save(s, nil, s.receipts)
        if resuming?, do: step(a, t, cleared, phase, false), else: throw(:unknown)

      _ ->
        throw(:unknown)
    end
  end

  defp status(a, t, s) do
    {:ok, obs} = invoke(s, t, fn -> a.status(t) end)
    obs
  end

  defp healthy?(%{release: r, machines: list}, r) when is_list(list) do
    Enum.any?(list, &match?(%{group: :web, state: :running}, &1)) and
      Enum.all?(list, fn m ->
        m[:digest] == r.digest and m[:revision] == r.revision and m[:group] in [:web, :worker] and
          ((m[:state] == :stopped and m[:checks] in [:configured, :passed]) or
             (m[:state] == :running and m[:checks] == :passed))
      end)
  end

  defp healthy?(_, _), do: false

  defp invoke(s, t, f) do
    ms = Map.get(t, :retry_ms, 5000)
    if !is_integer(ms) or ms < 0 or ms > 60_000, do: throw(:config)
    attempt(s, f, System.monotonic_time(:millisecond) + ms, 100)
  end

  defp attempt(s, f, deadline, delay) do
    Coordinator.current!(s)

    result =
      try do
        f.()
      rescue
        _ -> {:error, :unknown}
      catch
        _, _ -> {:error, :unknown}
      end

    case result do
      {:error, :busy} ->
        if System.monotonic_time(:millisecond) + delay >= deadline, do: throw(:busy)
        Process.sleep(delay)
        attempt(s, f, deadline, delay * 2)

      {:error, reason}
      when reason in [:unknown, :blocked, :stale, :missing_image, :incompatible] ->
        throw(reason)

      {:error, _} ->
        throw(:failed)

      :ok ->
        :ok

      {:ok, value} when is_map(value) ->
        result

      _ ->
        throw(:unknown)
    end
  end
end
