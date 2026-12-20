defmodule GoodBase.Runtime.Observation.Emitter.Context do
  @moduledoc """
  Process-local execution evidence. Attachment repairs invalidate frames and
  handoffs independently of the emitter sequence, which lives for the epoch.
  """

  alias GoodBase.Runtime.Observation.Schema

  @lease 60_000_000
  @stack {__MODULE__, :stack}
  @view {__MODULE__, :view}
  @sequence {__MODULE__, :sequence}

  @opaque token :: {reference(), integer(), binary(), binary()}

  @doc "Elapsed microseconds on the ingress clock."
  @spec now(map()) :: integer()
  def now(config) do
    System.convert_time_unit(
      System.monotonic_time() - config.ingress.origin_native,
      :native,
      :microsecond
    )
  end

  @doc "Generates a random 128-bit handle under the given prefix."
  @spec id(binary()) :: binary()
  def id(prefix), do: prefix <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  @doc "Advances the epoch-local emitter sequence before admission."
  @spec sequence(map()) :: {binary(), binary()}
  def sequence(config) do
    epoch = config.ingress.epoch

    {emitter, seq} =
      case Process.get(@sequence) do
        {^epoch, emitter, previous} -> {emitter, previous + 1}
        _ -> {id("em_"), 1}
      end

    Process.put(@sequence, {epoch, emitter, seq})
    {emitter, Integer.to_string(seq)}
  end

  @doc "Allocates a fresh view incarnation in this process."
  @spec mount(map()) :: binary()
  def mount(config) do
    view = id("lv_")
    Process.put(@view, {config.view_generation, view})
    view
  end

  @doc "Returns the connected incarnation if its mount generation is current."
  @spec view(map()) :: binary() | nil
  def view(%{view_generation: generation}) do
    case Process.get(@view) do
      {^generation, view} -> view
      _ -> nil
    end
  end

  @doc "Discards abandoned frames and records their loss at an execution boundary."
  @spec reset(map(), atom()) :: :ok
  def reset(config, family) do
    if stack(config) != [], do: loss(config, family, :context_lost)
    Process.delete(@stack)
    :ok
  end

  @doc "Snapshots the current stack for a scoped handoff."
  @spec save(map()) :: list()
  def save(config), do: stack(config)

  @doc "Reinstates frames under their original generation."
  @spec restore(map(), list()) :: :ok
  def restore(config, frames) do
    Process.put(@stack, {config.generation, frames})
    :ok
  end

  defp stack(%{generation: generation}) do
    case Process.get(@stack) do
      {^generation, frames} -> frames
      _ -> []
    end
  end

  defp active(config, family, time) do
    case stack(config) do
      [%{expires: expires} | _] when time >= expires ->
        reset(config, family)
        []

      frames ->
        frames
    end
  end

  @doc "Captures only a live parent and its remaining lease."
  @spec capture(map()) :: token() | nil
  def capture(config) do
    case active(config, :async, now(config)) do
      [%{expires: expires, links: %{"root_id" => root, "span_id" => parent}} | _] ->
        {config.generation, expires, root, parent}

      _ ->
        nil
    end
  end

  @doc "Validates a local token before linking a fresh async span."
  @spec handoff(map(), term(), integer()) :: map() | nil
  def handoff(%{generation: gen}, {gen, expires, root, parent}, time)
      when is_integer(expires) and time < expires and expires <= time + @lease do
    if Schema.id?(root, "root_") and Schema.id?(parent, "sp_") do
      child(:binary.copy(root), :binary.copy(parent), "propagated")
    end
  end

  def handoff(_, _, _), do: nil

  @doc "Links a point only to its currently executing parent."
  @spec point(map(), atom(), integer()) :: map()
  def point(config, family, time), do: links(active(config, family, time), :point)

  @doc "Establishes a bounded frame before attempting admission."
  @spec push(map(), atom(), map(), integer()) :: map()
  def push(config, family, frame, time) do
    frames = active(config, family, time)

    if length(frames) >= 16 do
      reset(config, family)
      Map.merge(frame, %{links: unlinked(), flags: ["context_lost" | frame.flags]})
    else
      expires =
        case frames do
          [] -> time + @lease
          [parent | _] -> min(parent.expires, time + @lease)
        end

      frame =
        frame
        |> Map.put_new_lazy(:links, fn -> links(frames, :span) end)
        |> Map.put(:expires, expires)

      restore(config, [frame | frames])
      frame
    end
  end

  @doc "Matches the immediate frame or invalidates the stack on a lost boundary."
  @spec pop(map(), atom(), binary(), term(), integer()) :: map() | nil
  def pop(config, family, kind, key, time) do
    case stack(config) do
      [%{kind: ^kind, key: ^key, expires: expires} = frame | rest]
      when time < expires and not is_nil(key) ->
        restore(config, rest)
        frame

      _ ->
        restore(config, [])
        loss(config, family, :context_lost)
        nil
    end
  end

  defp links([%{links: %{"root_id" => root, "span_id" => parent}} | _], _),
    do: child(root, parent, "scoped")

  defp links([], :span), do: root()

  defp links(_, _), do: unlinked()

  @doc "Begins an execution independently of ambient frames."
  @spec root() :: map()
  def root, do: %{"root_id" => id("root_"), "span_id" => id("sp_"), "evidence" => "root"}

  @spec child(binary(), binary(), binary()) :: map()
  def child(root, parent, evidence) do
    %{
      "root_id" => root,
      "span_id" => id("sp_"),
      "parent_span_id" => parent,
      "evidence" => evidence
    }
  end

  @doc "Allocates a standalone span without any causal assertion."
  @spec unlinked() :: map()
  def unlinked, do: %{"span_id" => id("sp_"), "evidence" => "unlinked"}

  @doc "Attempts to count a source gap even during store teardown."
  @spec loss(map(), atom(), atom()) :: :ok
  def loss(config, family, reason) do
    config.store.record_loss(config.ingress, family, reason)
    :ok
  catch
    _, _ -> :ok
  end
end
