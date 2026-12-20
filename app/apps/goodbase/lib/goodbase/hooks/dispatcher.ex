defmodule GoodBase.Hooks.Dispatcher do
  @moduledoc "Runs synchronous hooks in the caller against one validated runtime."
  alias GoodBase.Hooks.{
    Catalog,
    Context,
    Error,
    Event,
    Events,
    Invocation,
    Runtime,
    Schema,
    Selection,
    Target
  }

  alias GoodBase.Repo

  @doc "Revalidates a pinned address. Observer errors return `{:error, {:observer_failed, reason}}` so only retired targets return `{:error, :stale_binding}`."
  @spec deliver(Runtime.t(), Event.t(), Target.t()) :: :ok | {:error, term()}
  def deliver(runtime, event, target), do: Events.deliver(runtime, event, target)

  @doc "Stops at the first veto without changing the input."
  @spec check(Runtime.t(), Context.t(), String.t(), map()) :: :ok | {:error, Error.t()}
  def check(rt, ctx, key, data), do: dispatch(rt, ctx, key, :check, data, nil)

  @doc "Applies validated writable patches in dispatch order."
  @spec filter(Runtime.t(), Context.t(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def filter(rt, ctx, key, data), do: dispatch(rt, ctx, key, :filter, data, nil)

  @doc "Preserves item order and duplicates across handlers."
  @spec contribute(Runtime.t(), Context.t(), String.t(), map()) ::
          {:ok, [map()]} | {:error, Error.t()}
  def contribute(rt, ctx, key, data), do: dispatch(rt, ctx, key, :contribute, data, nil)

  @doc "Requires a managed transaction even when no handlers are selected."
  @spec action(Runtime.t(), Context.t(), String.t(), map()) :: :ok | {:error, Error.t()}
  def action(rt, ctx, key, data), do: dispatch(rt, ctx, key, :action, data, nil)

  @doc "Stages one event for the selected targets inside a managed transaction."
  @spec emit(Runtime.t(), Context.t(), String.t(), map()) :: :ok | {:error, Error.t()}
  def emit(rt, ctx, key, data), do: dispatch(rt, ctx, key, :emit, data, nil)

  @doc "Runs exactly one eligible override or the host default."
  @spec resolve(Runtime.t(), Context.t(), String.t(), map(), (-> {:ok, map()} | {:error, term()})) ::
          {:ok, map()} | {:error, Error.t()}
  def resolve(rt, ctx, key, data, default), do: dispatch(rt, ctx, key, :resolve, data, default)

  @doc "Returns host and enabled plugin summaries without executing handlers."
  @spec effective(Runtime.t(), Context.t(), String.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def effective(rt, ctx, key), do: dispatch(rt, ctx, key, :effective, :effective, nil)

  defp dispatch(rt, ctx, key, kind, data, default) do
    d = rt.catalog.definitions[key]
    meta = metadata(ctx, d, kind)

    trace(meta, fn ->
      with :ok <- validate(d, ctx, kind, data),
           {:ok, work} <- Selection.plan(rt, ctx, d, data) do
        run(kind, rt, ctx, d, data, work, default)
      else
        {:error, reason} -> failure(key, :selection_failed, nil, reason)
        :invalid -> failure(key, :selection_failed)
        code -> failure(key, code)
      end
    end)
  end

  defp validate(nil, _, _, _), do: :unknown_hook

  defp validate(d, ctx, kind, data) do
    cond do
      kind not in [:effective, d.kind] -> :wrong_kind
      not Context.valid?(ctx, d.scope) -> :invalid_context
      kind == :effective -> :ok
      not Schema.valid?(data, d.input) -> :invalid_input
      kind in [:action, :emit] and not Repo.managed_transaction?() -> :transaction_required
      true -> :ok
    end
  end

  defp run(:effective, _, _, _, _, work, _),
    do: {:ok, Enum.map(work, fn {h, _} -> Catalog.summary(h) end)}

  defp run(:emit, rt, ctx, d, data, work, _), do: Events.stage(rt, ctx, d, data, work)

  defp run(:resolve, _, _, d, _, [], default), do: result(default.(), d, nil, nil)

  defp run(:resolve, _, _, d, _, [_, _ | _], _), do: failure(d.key, :ambiguous_override)

  defp run(kind, rt, ctx, d, data, work, _) do
    initial =
      case kind do
        :filter -> {:ok, data}
        :contribute -> {:ok, []}
        _ -> :ok
      end

    result =
      Enum.reduce_while(work, initial, fn {h, t} = pair, acc ->
        inv = %Invocation{
          context: ctx,
          key: d.key,
          version: d.version,
          kind: kind,
          owner: h.owner,
          handler_id: h.id,
          binding: t.binding,
          rule: t.rule
        }

        input = if kind == :filter, do: elem(acc, 1), else: data

        with :ok <- Selection.current?(rt, pair) do
          result(Runtime.call(rt, h.callback, inv, input), d, h.id, acc)
        end
        |> advance()
      end)

    finalize(kind, result)
  end

  defp finalize(:contribute, {:ok, reversed}), do: {:ok, Enum.reverse(reversed)}

  defp finalize(_, result), do: result

  defp advance({:error, _} = error), do: {:halt, error}

  defp advance(success), do: {:cont, success}

  defp result({:error, r}, d, id, _), do: failure(d.key, :rejected, id, r)

  defp result(:ok, %{kind: k}, _, _) when k in [:check, :action], do: :ok

  defp result({:ok, patch}, %{kind: :filter} = d, id, {:ok, data}) do
    if Schema.patch?(patch, Map.take(d.input, d.writable)),
      do: {:ok, Map.merge(data, patch)},
      else: failure(d.key, :invalid_return, id)
  end

  defp result({:ok, items}, %{kind: :contribute} = d, id, {:ok, acc}) do
    if Schema.proper_list?(items) and Enum.all?(items, &Schema.valid?(&1, d.output)),
      do: {:ok, Enum.reverse(items, acc)},
      else: failure(d.key, :invalid_return, id)
  end

  defp result({:ok, item}, %{kind: :resolve} = d, id, _) do
    if Schema.valid?(item, d.output), do: {:ok, item}, else: failure(d.key, :invalid_return, id)
  end

  defp result(_, d, id, _), do: failure(d.key, :invalid_return, id)

  defp failure(key, code, id \\ nil, reason \\ nil),
    do: {:error, %Error{key: key, code: code, handler_id: id, reason: reason}}

  defp metadata(ctx, d, kind) do
    base = %{key: if(d, do: d.key, else: :unknown), kind: if(d, do: d.kind, else: kind)}

    if d && Context.valid?(ctx, d.scope),
      do: Map.merge(base, Map.take(ctx, [:account_id, :correlation_id])),
      else: base
  end

  defp trace(meta, fun) do
    start = System.monotonic_time()

    :telemetry.execute(
      [:goodbase, :hooks, :dispatch, :start],
      %{system_time: System.system_time()},
      meta
    )

    try do
      result = fun.()

      outcome =
        case result do
          {:error, e} -> e.code
          _ -> :ok
        end

      finish(:stop, start, meta, outcome)
      result
    catch
      kind, reason ->
        finish(:exception, start, meta, :exception)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp finish(event, start, meta, outcome),
    do:
      :telemetry.execute(
        [:goodbase, :hooks, :dispatch, event],
        %{duration: System.monotonic_time() - start},
        Map.put(meta, :outcome, outcome)
      )
end
