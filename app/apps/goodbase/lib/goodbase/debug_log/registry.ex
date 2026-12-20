defmodule GoodBase.DebugLog.Registry do
  @moduledoc """
  What apps have asked the debug log to capture.

  Registrations live in `:persistent_term`, outside the writer process, so
  they survive a writer restart and exist even when the debug log is
  disabled. Apps add to them through `GoodBase.DebugLog.register/1` and may
  pass `owner: tag` so `GoodBase.DebugLog.unregister/1` cleanly removes only
  that owner's registrations on shutdown or failed startup.
  """

  alias GoodBase.DebugLog.Handlers.Generic

  @key {__MODULE__, :registrations}
  @default_redact_keys ~w(password secret token authorization cookie api_key session)
  @empty_bucket %{handlers: [], capture: [], redact_keys: []}
  @empty_state %{unowned: @empty_bucket, owners: %{}}
  @options [:owner, :handlers, :capture, :redact_keys]
  @refused [[:goodbase, :debug_log], [:goodbase, :repo]]

  @doc """
  Validates `opts` and adds them to the stored registrations.

  Raises `ArgumentError` when anything in `opts` is invalid, in which case
  nothing is stored. See `GoodBase.DebugLog.register/1` for the options.
  """
  @spec register(keyword()) :: :ok
  def register(opts) when is_list(opts) do
    validate_options!(opts)

    added = %{
      handlers: opts |> option(:handlers) |> Enum.map(&validate_handler!/1),
      capture: opts |> option(:capture) |> Enum.map(&validate_event!/1),
      redact_keys: opts |> option(:redact_keys) |> Enum.map(&validate_redact_key!/1)
    }

    owner = Keyword.get(opts, :owner)
    state = state()

    next =
      if is_nil(owner) do
        %{state | unowned: merge_bucket(state.unowned, added)}
      else
        bucket = Map.get(state.owners, owner, @empty_bucket)
        %{state | owners: Map.put(state.owners, owner, merge_bucket(bucket, added))}
      end

    # Writing a persistent term triggers a global GC, so skip a no-op.
    if next != state, do: :persistent_term.put(@key, next)
    :ok
  end

  @doc """
  Removes all registrations belonging to `owner`. No-op if `owner` has no
  active registrations.
  """
  @spec unregister(term()) :: :ok
  def unregister(owner) do
    state = state()

    if Map.has_key?(state.owners, owner) do
      next = %{state | owners: Map.delete(state.owners, owner)}
      :persistent_term.put(@key, next)
    end

    :ok
  end

  @doc """
  Every registered handler module. The generic handler joins the list once
  an event is registered for generic capture, and is absent before that.
  """
  @spec handlers() :: [module()]
  def handlers do
    %{handlers: handlers, capture: capture} = registrations()
    if capture == [], do: handlers, else: handlers ++ [Generic]
  end

  @doc "The events registered for generic capture."
  @spec capture() :: [:telemetry.event_name()]
  def capture, do: registrations().capture

  @doc "The keys whose values are redacted: the defaults plus registered ones."
  @spec redact_keys() :: [String.t()]
  def redact_keys, do: Enum.uniq(@default_redact_keys ++ registrations().redact_keys)

  @doc "Returns the stored registrations, to hand back to `restore/1`. For tests."
  @spec snapshot() :: map()
  def snapshot, do: state()

  @doc "Replaces the stored registrations with a `snapshot/0`. For tests."
  @spec restore(map()) :: :ok
  def restore(%{unowned: _, owners: _} = saved) do
    :persistent_term.put(@key, saved)
  end

  def restore(%{handlers: _, capture: _, redact_keys: _} = flat) do
    :persistent_term.put(@key, %{unowned: flat, owners: %{}})
  end

  @doc "Forgets every registration. For tests."
  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@key)
    :ok
  end

  defp state do
    case :persistent_term.get(@key, @empty_state) do
      %{unowned: _, owners: _} = s -> s
      %{handlers: _, capture: _, redact_keys: _} = flat -> %{unowned: flat, owners: %{}}
    end
  end

  defp registrations do
    %{unowned: unowned, owners: owners} = state()

    owners
    |> Enum.sort_by(fn {owner, _} -> inspect(owner) end)
    |> Enum.reduce(unowned, fn {_owner, bucket}, acc -> merge_bucket(acc, bucket) end)
  end

  defp merge_bucket(left, right) do
    Map.new(left, fn {kind, values} -> {kind, Enum.uniq(values ++ right[kind])} end)
  end

  defp validate_options!(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "expected a keyword list, got: #{inspect(opts)}"
    end

    case Keyword.keys(opts) -- @options do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "unknown option(s) #{inspect(unknown)}, expected any of #{inspect(@options)}"
    end
  end

  defp option(opts, key) do
    case Keyword.get(opts, key, []) do
      list when is_list(list) -> list
      other -> raise ArgumentError, "#{inspect(key)} must be a list, got: #{inspect(other)}"
    end
  end

  defp validate_handler!(module) do
    unless is_atom(module) and Code.ensure_loaded?(module) and
             function_exported?(module, :events, 0) and function_exported?(module, :project, 3) do
      raise ArgumentError,
            "#{inspect(module)} is not a debug log handler: " <>
              "it must be a module that exports events/0 and project/3"
    end

    Enum.each(module.events(), &validate_event!/1)
    module
  end

  defp validate_event!(event) do
    unless is_list(event) and event != [] and Enum.all?(event, &is_atom/1) do
      raise ArgumentError,
            "a telemetry event must be a non-empty list of atoms, got: #{inspect(event)}"
    end

    if Enum.any?(@refused, &List.starts_with?(event, &1)) do
      raise ArgumentError,
            "the debug log refuses to capture #{inspect(event)}: " <>
              "its own events and Repo events would feed back into it"
    end

    event
  end

  defp validate_redact_key!(key) do
    unless is_binary(key) and key != "" and String.valid?(key) do
      raise ArgumentError, "a redact key must be a non-empty string, got: #{inspect(key)}"
    end

    key
  end
end
