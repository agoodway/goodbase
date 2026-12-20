defmodule GoodBase.Runtime.Tracing.Backend.Session do
  @moduledoc false

  @required [
    session_create: 3,
    function: 4,
    process: 4,
    info: 3,
    delivered: 2,
    session_destroy: 1
  ]
  @flags [:arity, :call, :monotonic_timestamp]

  @opaque handle :: {:goodbase_runtime, term()}

  @doc "Checks for OTP 27 or 28 and all trace session functions required by the backend."
  @spec supported?(binary(), module()) :: boolean()
  def supported?(release, api) do
    release in ["27", "28"] and Code.ensure_loaded?(api) and
      Enum.all?(@required, fn {name, arity} -> function_exported?(api, name, arity) end)
  end

  defp api, do: :trace

  @doc "Creates an isolated session for the collector. The owner must retain the handle for cleanup."
  @spec create(pid()) :: {:ok, handle()} | {:error, :tracer_conflict}
  def create(collector) do
    {:ok, {:goodbase_runtime, api().session_create(:goodbase_runtime, collector, [])}}
  catch
    _, _ -> {:error, :tracer_conflict}
  end

  @doc "Checks that every selected module still matches its recorded BEAM digest."
  @spec current?(map()) :: boolean()
  def current?(defs) do
    Enum.all?(defs, fn {{module, _, _}, md5} ->
      :erlang.get_module_info(module, :md5) == md5
    end)
  catch
    _, _ -> false
  end

  @doc "Installs and verifies the plan on one target. The owner must destroy the session even if setup fails."
  @spec install(handle(), map(), pid()) :: :ok | {:error, atom()}
  def install({:goodbase_runtime, session} = handle, plan, collector) do
    check_plan!(plan)

    Enum.each(plan.definitions, fn {mfa, _} ->
      check_deadline!(plan)
      1 = api().function(session, mfa, true, [:local])
      true = local?(session, mfa)
    end)

    check_plan!(plan)
    1 = api().process(session, plan.target, true, @flags)
    :ok = verify!(handle, plan, collector)
    check_deadline!(plan)
  catch
    :throw, reason when reason in [:deadline, :code_changed, :target_exit] -> {:error, reason}
    _, _ -> {:error, :tracer_conflict}
  end

  @doc "Checks the live target, code, patterns, flags and collector, throwing or raising on a mismatch."
  @spec verify!(handle(), map(), pid()) :: :ok
  def verify!({:goodbase_runtime, session}, plan, collector) do
    if not Process.alive?(plan.target), do: throw(:target_exit)
    if not current?(plan.definitions), do: throw(:code_changed)

    Enum.each(plan.definitions, fn {mfa, _} ->
      if not local?(session, mfa), do: throw(:code_changed)
    end)

    {:flags, flags} = api().info(session, plan.target, :flags)
    @flags = Enum.sort(flags)
    {:tracer, ^collector} = api().info(session, plan.target, :tracer)
    :ok
  end

  defp local?(session, mfa) do
    api().info(session, mfa, :traced) == {:traced, :local} and
      api().info(session, mfa, :match_spec) == {:match_spec, []}
  end

  defp check_plan!(plan) do
    check_deadline!(plan)
    if not current?(plan.definitions), do: throw(:code_changed)
    if not Process.alive?(plan.target), do: throw(:target_exit)
  end

  defp check_deadline!(plan) do
    if System.monotonic_time() >= plan.deadline, do: throw(:deadline)
    :ok
  end

  @doc "Clears this session’s target flags and returns the delivery reference to await before draining the collector."
  @spec disable!(handle(), pid()) :: reference()
  def disable!({:goodbase_runtime, session}, target) do
    1 = api().process(session, target, false, @flags)
    {:flags, []} = api().info(session, target, :flags)
    api().delivered(session, target)
  end

  @doc "Destroys the owned session and returns `:cleanup_unconfirmed` if the VM call fails."
  @spec destroy(handle()) :: :confirmed | :cleanup_unconfirmed
  def destroy({:goodbase_runtime, session}) do
    api().session_destroy(session)
    :confirmed
  catch
    _, _ -> :cleanup_unconfirmed
  end
end
