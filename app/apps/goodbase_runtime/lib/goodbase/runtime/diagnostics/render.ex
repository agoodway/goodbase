defmodule GoodBase.Runtime.Diagnostics.Render do
  @moduledoc """
  Stateless LiveView projections for EMIT's single attachment. EMIT owns the
  telemetry_span_context match, frame, identifiers, clocks and loss counters.
  Only the returned attributes, duration and flags belong in an event.
  """

  alias GoodBase.Runtime.Observation.Schema
  alias Phoenix.LiveView.Socket

  @sources [
    {[:phoenix, :live_view, :render], "lv.render"},
    {[:phoenix, :live_component, :update], "lv.component_update"}
  ]
  @max 9_223_372_036_854_775_807

  @type projection ::
          {:ok, map(), non_neg_integer() | nil, [binary()]} | {:error, :projection}
  @type callback_spec :: %{
          kind: binary(),
          phase: binary(),
          project: (map(), map() -> projection())
        }

  @doc """
  Returns six event names mapped to span descriptors, without attaching.
  Use Event.stage/4's label sets, with module names without the Elixir prefix.
  """
  @spec callbacks(Schema.labels()) :: %{[atom()] => callback_spec()}
  def callbacks(labels) do
    for {prefix, kind} <- @sources, edge <- [:start, :stop, :exception], into: %{} do
      project = &project(kind, edge, &1, &2, labels)
      {prefix ++ [edge], %{kind: kind, phase: Atom.to_string(edge), project: project}}
    end
  end

  defp project(
         kind,
         edge,
         measurements,
         %{socket: %Socket{view: view, transport_pid: pid}} = meta,
         labels
       )
       when is_map(measurements) and (is_pid(pid) or is_nil(pid)) do
    with {:ok, attrs} <- attributes(kind, meta),
         {:ok, attrs, flags} <- label({attrs, []}, labels, kind, "view", view),
         {:ok, attrs, flags} <- component({attrs, flags}, labels, kind, meta) do
      {duration, flags} = timing(edge, measurements, flags)
      {:ok, Map.put(attrs, "connected", is_pid(pid)), duration, Enum.uniq(flags)}
    end
  end

  defp project(_, _, _, _, _), do: {:error, :projection}

  defp attributes("lv.component_update", _), do: {:ok, %{}}

  defp attributes("lv.render", meta) do
    with {:ok, attrs} <- optional_boolean(%{}, meta, :force?, "force") do
      optional_boolean(attrs, meta, :changed?, "changed")
    end
  end

  defp optional_boolean(attrs, meta, key, name) do
    case Map.fetch(meta, key) do
      {:ok, value} when is_boolean(value) -> {:ok, Map.put(attrs, name, value)}
      :error -> {:ok, attrs}
      _ -> {:error, :projection}
    end
  end

  defp component(acc, labels, kind, %{component: module}),
    do: label(acc, labels, kind, "component", module)

  defp component({attrs, flags}, _, "lv.render", _), do: {:ok, attrs, flags}
  defp component(_, _, _, _), do: {:error, :projection}

  defp label({attrs, flags}, labels, kind, key, module)
       when is_atom(module) and module not in [nil, true, false] do
    name = String.replace_prefix(Atom.to_string(module), "Elixir.", "")

    cond do
      byte_size(name) > 96 ->
        {:ok, Map.put(attrs, key, "other"), ["label_oversize" | flags]}

      MapSet.member?(Map.get(labels, {kind, key}, MapSet.new()), name) ->
        {:ok, Map.put(attrs, key, :binary.copy(name)), flags}

      true ->
        {:ok, Map.put(attrs, key, "other"), ["redacted" | flags]}
    end
  end

  defp label(_, _, _, _, _), do: {:error, :projection}

  defp timing(:start, _, flags), do: {nil, flags}

  defp timing(_, %{duration: duration}, flags) when duration in 0..@max,
    do: {System.convert_time_unit(duration, :native, :microsecond), flags}

  defp timing(_, _, flags), do: {nil, ["timing_missing" | flags]}
end
