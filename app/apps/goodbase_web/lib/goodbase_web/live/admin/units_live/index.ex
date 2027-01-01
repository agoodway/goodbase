defmodule GoodBaseWeb.Admin.UnitsLive.Index do
  @moduledoc """
  Every unit in the feature catalog, with two separate answers for each: is
  it tested on the deployed commit, and is it working in production over the
  last 60 minutes. Counts load after the page renders, so a slow or missing
  Observability never holds up the list. A plugin's unit names its plugin,
  and a notice names each plugin whose shipped results aren't used.
  `UnitsLive.Show` has one unit's outcomes and history.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Features
  alias GoodBase.Features.Results
  alias GoodBaseWeb.Admin.UnitsLive.{Answers, Report}

  @impl true
  def mount(_params, _session, socket) do
    catalog = Features.catalog()
    window = Report.window(nil)
    keys = catalog.units |> Enum.map(&hd(&1.operations)) |> Enum.uniq()
    observed = keys |> Enum.filter(&Map.has_key?(catalog.observed, &1))

    socket =
      assign(socket,
        page_title: "Units",
        catalog: catalog,
        run: Results.deployed(),
        window: window,
        counts: :loading
      )

    {:ok, if(connected?(socket), do: load(socket, observed), else: socket)}
  end

  defp load(socket, []), do: assign(socket, :counts, {:ok, %{}})

  defp load(socket, keys) do
    window = socket.assigns.window

    start_async(socket, :counts, fn ->
      Features.counts(keys, Map.take(window, [:from, :to, :bucket_seconds]))
    end)
  end

  @impl true
  def handle_async(:counts, {:ok, result}, socket),
    do: {:noreply, assign(socket, :counts, result)}

  def handle_async(:counts, {:exit, _}, socket),
    do: {:noreply, assign(socket, :counts, {:error, :unavailable})}

  @impl true
  def render(assigns) do
    run = with {:ok, run} <- assigns.run, do: run, else: (_ -> nil)
    assigns = assign(assigns, :rows, rows(assigns, run))

    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Units" active={:units}>
      <p class="text-sm text-muted">
        Each unit is one thing the product does for someone. Tests says whether the
        deployed commit's tests prove its outcomes. Production counts every call to its operation,
        from any caller, over the {@window.label}. A minute shows about a minute after it ends.
      </p>

      <Answers.results run={@run} id="units-results" />
      <Answers.plugin_results
        :for={id <- @catalog.plugins |> Map.keys() |> Enum.sort()}
        id={"units-plugin-#{id}"}
        plugin={id}
        run={@run}
        shipped={with {:ok, run} <- @run, do: Results.plugin(run, id)}
      />
      <Answers.counts_notice counts={@counts} id="units-counts" />

      <.notice
        :if={@catalog.problems != []}
        id="units-problems"
        kind="error"
      >
        <:title>Catalog entries were skipped</:title>
        <ul class="list-disc space-y-1 pl-4">
          <li :for={problem <- @catalog.problems}>
            <span class="font-mono text-xs">{problem.source}</span>: {problem.message}
          </li>
        </ul>
      </.notice>

      <.table id="units" rows={@rows} row_id={&"unit-#{&1.unit.id}"} empty={@rows == []}>
        <:empty_state>
          <.empty_state id="units-empty" icon="hero-squares-2x2" title="No units declared">
            Declare units in a module that implements
            <.tag>GoodBase.Features.Source</.tag>
            and register it under <.tag>config :goodbase, :extra_feature_sources</.tag>.
          </.empty_state>
        </:empty_state>
        <:col :let={row} label="Unit">
          <div>
            <.text_link id={"unit-link-#{row.unit.id}"} navigate={~p"/admin/units/#{row.unit.id}"}>
              {row.unit.name}
            </.text_link>
            <p class="font-mono text-xs text-muted">{row.unit.id}</p>
            <p :if={row.unit.plugin} class="text-xs text-muted">
              From the plugin <span class="font-mono">{row.unit.plugin}</span>
            </p>
          </div>
        </:col>
        <:col :let={row} label="Tests">
          <Answers.tested id={"unit-tested-#{row.unit.id}"} tested={row.tested} />
        </:col>
        <:col :let={row} label="Production">
          <Answers.working
            id={"unit-working-#{row.unit.id}"}
            counts={@counts}
            production={row.production}
            observed={row.observed}
            over_limit={row.over_limit}
          />
        </:col>
      </.table>
    </Layouts.admin>
    """
  end

  defp rows(assigns, run) do
    for unit <- assigns.catalog.units do
      key = hd(unit.operations)
      production = production(assigns.counts, key, assigns.window)
      outcome_rows = Report.rows(unit, run, production, Report.sharing(assigns.catalog, unit))

      %{
        unit: unit,
        observed: Map.has_key?(assigns.catalog.observed, key),
        over_limit: key in assigns.catalog.over_limit,
        production: production,
        tested: Report.tested(outcome_rows, run)
      }
    end
  end

  defp production({:ok, counts}, key, window) do
    case Map.fetch(counts, key) do
      {:ok, entry} -> Report.production(entry, window)
      :error -> nil
    end
  end

  defp production(_counts, _key, _window), do: nil
end
