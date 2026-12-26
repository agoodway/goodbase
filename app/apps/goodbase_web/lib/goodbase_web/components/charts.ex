defmodule GoodBaseWeb.Components.Charts do
  @moduledoc """
  The charts pattern: numbers drawn to compare at a glance. A bar chart of
  values over time and a ranked list of values with proportional bars.

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. Each chart is drawn with HTML on the theme
  tokens and carries its numbers as a table for screen readers; a page maps
  its records to `%{label: ..., value: ...}` points.
  """
  use Phoenix.Component

  @doc """
  Renders values over time as vertical bars, oldest first, with the largest
  value marked on the axis and the first, middle and last labels under it.
  Each point is a map with a `label` (a period such as `"2026-12-10"`) and a
  numeric `value`. `format` turns a value into text. When every value is zero
  the plot shows `empty`.

  ## Examples

      <.bar_chart
        id="visitors-chart"
        label="Visitors per day"
        points={[%{label: "2026-12-09", value: 12}, %{label: "2026-12-10", value: 30}]}
      />
  """
  attr :id, :string, required: true
  attr :label, :string, required: true, doc: "the chart's name, read by screen readers"
  attr :points, :list, required: true, doc: "maps with a `label` and a numeric `value`"
  attr :format, :any, default: &__MODULE__.format_number/1, doc: "a function of a value"
  attr :empty, :string, default: "No data in this range."
  attr :class, :any, default: nil

  def bar_chart(assigns) do
    max = assigns.points |> Enum.map(& &1.value) |> Enum.max(fn -> 0 end)
    assigns = assign(assigns, max: max, axis: axis_labels(assigns.points))

    ~H"""
    <figure id={@id} class={["ui-chart", @class]}>
      <div class="ui-chart-frame" aria-hidden="true">
        <div class="ui-chart-scale">
          <span>{if @max > 0, do: @format.(@max)}</span>
          <span>{@format.(0)}</span>
        </div>
        <div class="ui-chart-plot">
          <span
            :for={point <- @points}
            class="ui-chart-bar"
            title={"#{point.label}: #{@format.(point.value)}"}
          >
            <span class="ui-chart-fill" style={"height: #{percent(point.value, @max)}%"}></span>
          </span>
          <p :if={@max == 0} class="ui-chart-empty">{@empty}</p>
        </div>
      </div>
      <div class="ui-chart-axis" aria-hidden="true">
        <span :for={label <- @axis}>{label}</span>
      </div>
      <%!-- A table ignores the 1px size of sr-only, so a hidden one alone makes the page scroll. --%>
      <div class="sr-only">
        <table>
          <caption>{@label}</caption>
          <tbody>
            <tr :for={point <- @points}>
              <th scope="row">{point.label}</th>
              <td>{@format.(point.value)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </figure>
    """
  end

  @doc """
  Renders a ranked list: each row's label over a bar as long as its share of
  the largest value, with the value at the end. Pass rows largest first. Each
  row is a map with a `label` and a numeric `value`. `label` and
  `value_label` name the two columns. With no rows it shows `empty`.

  ## Examples

      <.bar_list
        id="top-sources"
        label="Source"
        value_label="Visitors"
        rows={[%{label: "google", value: 120}, %{label: "Direct", value: 80}]}
      />
  """
  attr :id, :string, required: true
  attr :rows, :list, required: true, doc: "maps with a `label` and a numeric `value`"
  attr :label, :string, required: true, doc: "the heading of the label column"
  attr :value_label, :string, required: true, doc: "the heading of the value column"
  attr :format, :any, default: &__MODULE__.format_number/1, doc: "a function of a value"
  attr :empty, :string, default: "No data in this range."
  attr :class, :any, default: nil

  def bar_list(assigns) do
    assigns = assign(assigns, :max, assigns.rows |> Enum.map(& &1.value) |> Enum.max(fn -> 0 end))

    ~H"""
    <div id={@id} class={["ui-bar-list", @class]}>
      <table :if={@rows != []}>
        <thead>
          <tr>
            <th scope="col">{@label}</th>
            <th scope="col" class="ui-bar-list-value">{@value_label}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <td class="ui-bar-list-label">
              <span class="ui-bar-list-fill" style={"width: #{percent(row.value, @max)}%"}></span>
              <span class="ui-bar-list-text" title={row.label}>{row.label}</span>
            </td>
            <td class="ui-bar-list-value">{@format.(row.value)}</td>
          </tr>
        </tbody>
      </table>
      <p :if={@rows == []} class="ui-bar-list-empty">{@empty}</p>
    </div>
    """
  end

  @doc "Formats a count with thousands separators: `12345` becomes `\"12,345\"`."
  @spec format_number(number()) :: String.t()
  def format_number(value) when is_float(value), do: value |> round() |> format_number()

  def format_number(value) when is_integer(value) do
    value
    |> Integer.to_string()
    |> String.replace(~r/\B(?=(\d{3})+(?!\d))/, ",")
  end

  defp percent(_value, max) when max <= 0, do: 0
  defp percent(value, max), do: Float.round(value / max * 100, 2)

  # The first, middle and last labels; fewer when there are fewer points.
  defp axis_labels([]), do: []

  defp axis_labels(points) do
    last = length(points) - 1

    [0, div(last, 2), last]
    |> Enum.uniq()
    |> Enum.map(&Enum.at(points, &1).label)
  end
end
