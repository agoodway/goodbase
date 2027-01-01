defmodule GoodBaseWeb.Admin.UnitsLive.Show do
  @moduledoc """
  One unit: whether each outcome is tested on the deployed commit, how often
  production records it, and when failures began and on which build. The
  window is the last 60 minutes, 6 hours or day (`?window=60m|6h|24h`);
  counts never read more than a day. They load after the page renders.

  A plugin's unit names its plugin. An outcome only the plugin's shipped
  results prove reads "Tested by plugin" in gray, with the Goodbase commit
  those tests ran against; green "Tested" always means this product's own
  test passed on the deployed commit. When the plugin's results aren't
  used, a notice says why.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Features
  alias GoodBase.Features.{Catalog, Results}
  alias GoodBaseWeb.Admin.UnitsLive.{Answers, Report}

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    catalog = Features.catalog()

    case Catalog.fetch_unit(catalog, id) do
      {:ok, unit} ->
        {:ok,
         assign(socket,
           page_title: unit.name,
           unit: unit,
           observed: Enum.filter(unit.operations, &Map.has_key?(catalog.observed, &1)),
           over_limit: Enum.filter(unit.operations, &(&1 in catalog.over_limit)),
           shared: Report.sharing(catalog, unit),
           run: Results.deployed(),
           examples: examples(),
           counts: :loading
         )}

      :error ->
        {:ok,
         socket
         |> put_flash(:error, "No unit #{id} is declared.")
         |> push_navigate(to: ~p"/admin/units")}
    end
  end

  # The app that records examples may be missing from this build.
  defp examples do
    module = Application.get_env(:goodbase_web, :unit_examples)
    if module && Code.ensure_loaded?(module), do: module
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = assign(socket, :window, Report.window(params["window"]))
    {:noreply, if(connected?(socket), do: load(socket), else: socket)}
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, socket |> assign(:window, Report.window(socket.assigns.window.key)) |> load()}
  end

  defp load(%{assigns: %{observed: []}} = socket), do: assign(socket, :counts, {:ok, %{}})

  defp load(socket) do
    %{observed: keys, window: window} = socket.assigns
    query = Map.take(window, [:from, :to, :bucket_seconds])

    socket
    |> assign(:counts, :loading)
    |> start_async(:counts, fn -> Features.counts(keys, query) end)
  end

  # A newer start_async under the same name discards this one's result.
  @impl true
  def handle_async(:counts, {:ok, result}, socket),
    do: {:noreply, assign(socket, :counts, result)}

  def handle_async(:counts, {:exit, _}, socket),
    do: {:noreply, assign(socket, :counts, {:error, :unavailable})}

  @impl true
  def render(assigns) do
    unit = assigns.unit
    key = hd(unit.operations)
    run = with {:ok, run} <- assigns.run, do: run, else: (_ -> nil)
    production = production(assigns.counts, key, assigns.window)
    rows = Report.rows(unit, run, production, assigns.shared)

    assigns =
      assign(assigns,
        key: key,
        first_observed: key in assigns.observed,
        commit: commit(assigns.run),
        production: production,
        rows: rows,
        tested: Report.tested(rows, run),
        shipped: run && Report.shipped(unit, run),
        queries: Report.queries(rows),
        others: others(assigns, tl(unit.operations))
      )

    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title={@unit.name} active={:units}>
      <:actions>
        <.button_group id="unit-window" label="Window">
          <.button
            :for={{key, label} <- Report.windows()}
            id={"unit-window-#{key}"}
            patch={~p"/admin/units/#{@unit.id}?#{[window: key]}"}
            size="sm"
            variant={if(@window.key == key, do: "primary", else: "outline")}
            aria-current={@window.key == key && "true"}
            aria-label={String.capitalize(label)}
          >
            {key}
          </.button>
        </.button_group>
        <.button
          id="unit-refresh"
          size="sm"
          variant="ghost"
          icon="hero-arrow-path-mini"
          phx-click="refresh"
        >
          Refresh
        </.button>
      </:actions>

      <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
        <p class="font-mono text-xs text-muted">
          <.link navigate={~p"/admin/units"} class="hover:text-base-content">Units</.link>
          / {@unit.id}
        </p>
        <p id="unit-scope" class="font-mono text-xs text-muted">
          {if @commit, do: "Commit #{Report.short(@commit)}, "}{@window.label} to {Report.time(
            @window.to
          )} UTC
        </p>
      </div>

      <p :if={@unit.plugin} id="unit-owner" class="text-sm text-muted">
        From the plugin <span class="font-mono">{@unit.plugin}</span>
      </p>

      <Answers.plugin_results
        :if={@unit.plugin}
        id="unit-plugin-results"
        plugin={@unit.plugin}
        unit={@unit.id}
        run={@run}
        shipped={@shipped}
      />
      <Answers.counts_notice counts={@counts} id="unit-counts" />

      <section
        id="unit-verdicts"
        class="grid gap-4 border-y border-[var(--line)] py-4 sm:grid-cols-2 sm:gap-6"
      >
        <div id="unit-tested">
          <h2 class="font-mono text-[11px] font-semibold uppercase tracking-[0.05em] text-muted">
            Is it tested?
          </h2>
          <.tested_verdict run={@run} tested={@tested} rows={@rows} shipped={@shipped} />
        </div>
        <div id="unit-working">
          <h2 class="font-mono text-[11px] font-semibold uppercase tracking-[0.05em] text-muted">
            Is it working?
          </h2>
          <.working_verdict
            counts={@counts}
            production={@production}
            observed={@first_observed}
            over_limit={@key in @over_limit}
            operation={elem(@key, 0)}
            window={@window}
          />
          <.shared_note :if={@production} units={@shared} operation={elem(@key, 0)} />
        </div>
      </section>

      <.table id="unit-outcomes" rows={@rows} row_id={&"outcome-#{&1.outcome}"}>
        <:col :let={row} label="Outcome">{Report.label(row.outcome)}</:col>
        <:col :let={row} label="What must be true">
          <span :if={row.must}>{row.must}</span>
          <span :if={is_nil(row.must) and row.test == :fault} class="text-muted">A fault</span>
          <span :if={is_nil(row.must) and row.test != :fault} class="text-muted">Not declared</span>
        </:col>
        <:col :let={row} label="Tests">
          <.test_mark id={"outcome-test-#{row.outcome}"} row={row} />
        </:col>
        <:col :let={row} label="Production">
          <span id={"outcome-count-#{row.outcome}"} class="font-mono tabular-nums">
            {Report.count(row.count, @production)}
          </span>
        </:col>
      </.table>

      <p :if={@production} id="unit-unseen" class="text-xs text-muted">
        {unseen(@rows, @production)} Production counts every {elem(@key, 0)} call, from any caller.
      </p>

      <div id="unit-facts">
        <.stats>
          <:stat label="Queries in tests" description="Tests">
            <span id="unit-queries">
              {measured(@queries)}
            </span>
          </:stat>
          <:stat label="p95 duration" description="Observability">
            <span id="unit-p95">{if @production, do: Report.p95(@production.p95_us), else: "—"}</span>
          </:stat>
          <:stat label="Minutes recorded" description="Observability">
            <span id="unit-minutes">
              {if @production,
                do: "#{@production.minutes.recorded} of #{@production.settled}",
                else: "—"}
            </span>
          </:stat>
        </.stats>
      </div>

      <.panel
        :if={@production && @production.state == :recorded}
        id="unit-history"
        title="Failures by build"
      >
        <.bar_chart
          id="unit-failures-chart"
          label={"Failures per #{interval(@window)}"}
          points={@production.points}
          empty={
            if @production.coverage == :complete,
              do: "No failures in this window.",
              else: "No failures in the recorded minutes."
          }
        />
        <p :if={@production.missing > 0} id="unit-chart-gaps" class="mt-2 text-xs text-muted">
          {@production.missing} of {@production.settled} minutes weren't recorded. The chart shows them as zero.
        </p>
        <div class="mt-4">
          <.table id="unit-builds" rows={@production.builds} row_id={&"build-#{&1.build_id}"}>
            <:col :let={build} label="Build">
              <span class="font-mono text-xs">{build.build_id}</span>
            </:col>
            <:col :let={build} label="Seen (UTC)">
              <span class="whitespace-nowrap font-mono text-xs">
                {Report.time(build.first_at)} to {Report.time(
                  DateTime.add(build.last_at, @window.bucket_seconds)
                )}
              </span>
            </:col>
            <:col :let={build} label="Attempts">
              <span class="font-mono tabular-nums">{Report.count(build.attempts, @production)}</span>
            </:col>
            <:col :let={build} label="Failures">
              <span class="font-mono tabular-nums">{Report.count(build.faults, @production)}</span>
            </:col>
            <:col :let={build} label="First failure (UTC)">
              <span class="font-mono text-xs">
                {if build.first_fault_at,
                  do: Report.span(build.first_fault_at, @window),
                  else: "—"}
              </span>
            </:col>
          </.table>
        </div>
      </.panel>

      <.live_component
        :if={@examples}
        module={@examples}
        id="unit-examples"
        operation={@key}
        window={@window}
        builds={if @production, do: Enum.map(@production.builds, & &1.build_id), else: []}
        current_scope={@current_scope}
      />

      <.panel :if={@others != []} id="unit-operations" title="Other operations in this unit">
        <.table id="unit-other-operations" rows={@others} row_id={&"operation-#{&1.name}"}>
          <:col :let={op} label="Operation"><span class="font-mono text-xs">{op.name}</span></:col>
          <:col :let={op} label="Attempts">
            <span class="font-mono tabular-nums">{other_count(op, :attempts)}</span>
          </:col>
          <:col :let={op} label="Failures">
            <span class="font-mono tabular-nums">{other_count(op, :faults)}</span>
          </:col>
        </.table>
      </.panel>

      <p :if={@unit.routes != []} id="unit-routes" class="text-xs text-muted">
        Routes: <span :for={route <- @unit.routes} class="mr-2 font-mono">{route}</span>
      </p>
    </Layouts.admin>
    """
  end

  attr :run, :any, required: true
  attr :tested, :map, required: true
  attr :rows, :list, required: true
  attr :shipped, :map, default: nil

  defp tested_verdict(%{run: {:error, _}} = assigns) do
    ~H"""
    <Answers.results run={@run} id="unit-results" />
    """
  end

  defp tested_verdict(assigns) do
    assigns =
      assign(assigns,
        title: tested_title(assigns.tested, assigns.shipped),
        detail: tested_detail(assigns)
      )

    ~H"""
    <p id="unit-tested-title" class="font-semibold">{@title}</p>
    <p :if={@detail != ""} class="text-sm text-muted">{@detail}</p>
    <Answers.results run={@run} id="unit-results" />
    """
  end

  defp tested_title(%{kind: :failed} = t, _shipped),
    do: "#{t.failed} of #{Report.outcomes(t.total)} failed"

  defp tested_title(%{kind: :partial} = t, _shipped),
    do: "Partial run: #{t.tested} of #{Report.outcomes(t.total)} tested"

  defp tested_title(%{kind: :plugin_none}, %{state: :out_of_date}),
    do: "No results for the installed code"

  defp tested_title(%{kind: :plugin_none}, %{state: :none}),
    do: "The plugin ships no test results"

  defp tested_title(%{kind: :plugin_none}, %{state: :invalid}),
    do: "The plugin's test results can't be read"

  defp tested_title(%{kind: :plugin_none}, nil), do: "No results from the plugin"

  defp tested_title(%{kind: :plugin, own: 0} = t, _shipped),
    do: "#{t.tested} of #{Report.outcomes(t.total)} tested by the plugin"

  defp tested_title(%{kind: :plugin, by_plugin: 0} = t, _shipped),
    do: "#{t.tested} of #{Report.outcomes(t.total)} tested by this product"

  defp tested_title(%{kind: :plugin} = t, _shipped),
    do: "#{t.tested} of #{Report.outcomes(t.total)} tested, #{t.own} by this product"

  defp tested_title(t, _shipped), do: "#{t.tested} of #{Report.outcomes(t.total)} tested"

  defp tested_detail(%{tested: %{kind: :passed, total: 2}}), do: "Both passed on this commit."
  defp tested_detail(%{tested: %{kind: :passed, total: 1}}), do: "It passed on this commit."
  defp tested_detail(%{tested: %{kind: :passed}}), do: "All passed on this commit."

  defp tested_detail(%{rows: rows, tested: tested, shipped: shipped}) do
    groups = Enum.group_by(rows, & &1.test, & &1.outcome)

    gaps =
      [:failed, :plugin_failed, :no_test, :skipped, :plugin_skipped, :not_run, :undeclared]
      |> Enum.filter(&Map.has_key?(groups, &1))
      |> Enum.map(&gap(&1, groups[&1]))

    Enum.join(plugin_commit(rows) ++ gaps ++ plugin_none(tested, shipped, groups), " ")
  end

  # The plugin ships one file, so all its results ran against one commit.
  defp plugin_commit(rows) do
    case Enum.find(rows, &(&1.result && &1.result.plugin)) do
      nil ->
        []

      row ->
        [
          "The plugin's tests ran against Goodbase #{Report.short(row.result.goodbase_commit)}. This product may run a different commit."
        ]
    end
  end

  # Without the plugin's results the notice above says why, so the verdict
  # only says what is left.
  defp plugin_none(_tested, _shipped, groups) when not is_map_key(groups, :plugin_none), do: []

  defp plugin_none(_tested, %{state: :matched}, %{plugin_none: outcomes}),
    do: ["The plugin has no test of #{lower(outcomes)}, and neither does this product."]

  defp plugin_none(%{kind: :plugin_none}, _shipped, _groups), do: []

  defp plugin_none(_tested, _shipped, %{plugin_none: [one]}),
    do: ["#{Report.label(one)} has no results."]

  defp plugin_none(_tested, _shipped, %{plugin_none: outcomes}),
    do: ["#{Report.outcomes_sentence(outcomes)} have no results."]

  defp gap(:failed, outcomes), do: "#{Report.outcomes_sentence(outcomes)} failed on this commit."

  defp gap(:plugin_failed, outcomes),
    do: "#{Report.outcomes_sentence(outcomes)} failed in the plugin's tests."

  defp gap(:plugin_skipped, outcomes),
    do: "The plugin skipped its tests of #{lower(outcomes)}."

  defp gap(:no_test, [one]), do: "#{Report.label(one)} has no test tagged with it."

  defp gap(:no_test, outcomes),
    do: "#{Report.outcomes_sentence(outcomes)} have no test tagged with them."

  defp gap(:skipped, [one]), do: "#{Report.label(one)}'s test was skipped."
  defp gap(:skipped, outcomes), do: "The tests of #{lower(outcomes)} were skipped."
  defp gap(:not_run, outcomes), do: "The partial run didn't run #{lower(outcomes)}."

  defp gap(:undeclared, [one]),
    do: "#{Report.label(one)} happens in production, but no test checks what it leaves behind."

  defp gap(:undeclared, outcomes),
    do:
      "#{Report.outcomes_sentence(outcomes)} happen in production, but no test checks what they leave behind."

  defp lower(outcomes), do: outcomes |> Enum.map(&Atom.to_string/1) |> Report.join()

  attr :counts, :any, required: true
  attr :production, :map, default: nil
  attr :observed, :boolean, required: true
  attr :over_limit, :boolean, default: false
  attr :operation, :string, required: true
  attr :window, :map, required: true

  defp working_verdict(assigns) do
    {title, detail} = working(assigns)
    assigns = assign(assigns, title: title, detail: detail)

    ~H"""
    <div :if={@counts == :loading and @observed} class="space-y-2" role="status">
      <.skeleton class="h-5 w-56" />
      <.skeleton class="w-72" />
      <span class="sr-only">Loading production counts</span>
    </div>
    <p :if={@title} id="unit-working-title" class="font-semibold">{@title}</p>
    <p :if={@detail} class="text-sm text-muted">{@detail}</p>
    """
  end

  defp working(%{over_limit: true}),
    do:
      {"Not recorded: over the limit",
       "This product already records #{Catalog.limit()} operations, the most it can. Turn one off with observe to record this one."}

  defp working(%{observed: false, operation: op}),
    do: {"Not observed", "#{op} is turned off with observe, so production doesn't count it."}

  defp working(%{counts: :loading}), do: {nil, nil}

  defp working(%{counts: {:error, :not_configured}}),
    do: {"Observability is off", "Production isn't counted."}

  defp working(%{production: nil}),
    do: {"Counts unavailable", "Tests still show. Refresh to try again."}

  defp working(%{production: %{state: :not_recorded, settled: 0}}),
    do: {"Not recorded", "No minute of this window is kept and settled yet."}

  defp working(%{production: %{state: :not_recorded} = p, operation: op}) do
    if p.minutes.no_collector == p.settled do
      {"Not recorded",
       "No collector wrote a heartbeat in the #{p.settled} settled minutes: the app wasn't running, or collection is off."}
    else
      {"Not recorded",
       "Collectors ran but none recorded #{op}, so the running build doesn't observe it."}
    end
  end

  defp working(%{production: p, window: window}) do
    cond do
      p.faults > 0 ->
        {"#{Report.count(p.faults, p)} failures in #{String.downcase(Report.count(p.attempts, p))} attempts",
         began(p, window) <> missing(p)}

      p.coverage == :unknown ->
        {"Coverage unknown",
         "Two collectors claimed one node, or an unexpected node reported, so counts may be too high or too low. No failures counted."}

      p.coverage == :partial ->
        {"Incomplete: #{Answers.incomplete(p)}",
         "No failures in the minutes recorded. The rest is unknown."}

      p.attempts == 0 ->
        {"No calls", "Every minute of the #{window.label} was recorded, with no calls."}

      true ->
        {"0 failures in #{Report.number(p.attempts)} attempts",
         "Every minute of the #{window.label} was recorded."}
    end
  end

  # Only a complete window shows when failures began. Otherwise an earlier one
  # may have gone unrecorded, as it may on a node nobody expected, so without
  # `expected_nodes` the provider can't say the window is complete.
  defp began(%{first_fault: %{at: at, build_id: build}} = p, window) do
    first =
      if p.coverage == :complete and p.complete == true,
        do: "Failures began",
        else: "The first recorded failure was"

    if DateTime.compare(at, window.from) == :gt,
      do: "#{first} #{Report.during(at, window)} on build #{build}.",
      else:
        "Already failing #{Report.during(at, window)}, when the window starts, on build #{build}. Choose a longer window to see when it began."
  end

  defp missing(%{coverage: :complete}), do: ""
  defp missing(%{coverage: :unknown} = p), do: " #{Answers.incomplete(p)}."
  defp missing(p), do: " #{Answers.incomplete(p)}, so the counts are minimums."

  attr :units, :list, required: true
  attr :operation, :string, required: true

  defp shared_note(%{units: []} = assigns), do: ~H""

  defp shared_note(assigns) do
    assigns = assign(assigns, last: length(assigns.units) - 1)

    ~H"""
    <p id="unit-shared" class="mt-2 text-sm text-muted" phx-no-format>
      {@operation} is also the first operation of <%= for {unit, i} <- Enum.with_index(@units) do %>{separator(i, @last)}<.text_link id={"unit-shared-#{unit.id}"} navigate={~p"/admin/units/#{unit.id}"}>{unit.name}</.text_link><% end %>, so these counts include {if @last == 0, do: "its", else: "their"} calls.
    </p>
    """
  end

  defp separator(0, _last), do: ""
  defp separator(i, i), do: " and "
  defp separator(_i, _last), do: ", "

  attr :id, :string, required: true
  attr :row, :map, required: true

  defp test_mark(assigns) do
    {kind, tag, note} = mark(assigns.row)
    assigns = assign(assigns, kind: kind, tag: tag, note: note)

    ~H"""
    <div id={@id}>
      <.status_badge kind={@kind}>{@tag}</.status_badge>
      <p :if={@note} class="mt-1 text-xs text-muted">{@note}</p>
    </div>
    """
  end

  defp mark(%{test: :passed, result: r}),
    do: {"primary", "Tested", "Passed on this commit#{queries(r)}"}

  defp mark(%{test: :failed, result: r}),
    do: {"error", "Failed", "Failed on this commit#{queries(r)}"}

  defp mark(%{test: :plugin_passed}), do: {"neutral", "Tested by plugin", nil}

  defp mark(%{test: :plugin_failed, result: r}),
    do:
      {"error", "Failed",
       "The plugin's test failed against Goodbase #{Report.short(r.goodbase_commit)}"}

  defp mark(%{test: :plugin_skipped}),
    do: {"neutral", "Not tested", "The plugin skipped its test"}

  defp mark(%{test: :plugin_none}), do: {"neutral", "No results", nil}
  defp mark(%{test: :skipped}), do: {"error", "Not tested", "Its test was skipped or excluded"}
  defp mark(%{test: :no_test}), do: {"error", "Not tested", "No test is tagged with it"}

  defp mark(%{test: :shared, declared_by: name}),
    do: {"neutral", "Shared", "#{name} declares it. This unit doesn't"}

  defp mark(%{test: :undeclared}), do: {"error", "Not tested", "The unit doesn't declare it"}
  defp mark(%{test: :not_run}), do: {"neutral", "Not run", "The partial run skipped it"}
  defp mark(%{test: :no_results}), do: {"neutral", "No results", nil}
  defp mark(%{test: :fault}), do: {"error", "Fault", "Faults need no test"}

  defp queries(%{queries: nil}), do: ""
  defp queries(%{queries: 1, budget: nil}), do: ", 1 query"
  defp queries(row), do: ", #{measured(row)} queries"

  defp measured(nil), do: "Not measured"
  defp measured(%{queries: q, budget: nil}), do: "#{q}"
  defp measured(%{queries: q, budget: b}), do: "#{q} of #{b}"

  defp unseen(rows, production) do
    case Report.unseen(rows) do
      [] ->
        ""

      outcomes ->
        where =
          if production.coverage == :complete, do: "recorded", else: "in the recorded minutes"

        "#{Report.outcomes_sentence(outcomes)}: none #{where}."
    end
  end

  defp interval(%{bucket_seconds: 60}), do: "minute"
  defp interval(%{bucket_seconds: s}), do: "#{div(s, 60)} minutes"

  defp commit({:ok, run}), do: run.commit
  defp commit({:error, {_, commit}}), do: commit
  defp commit({:error, :no_revision}), do: nil

  defp production({:ok, counts}, key, window) do
    case Map.fetch(counts, key) do
      {:ok, entry} ->
        entry
        |> Report.production(window)
        |> Map.put(:complete, entry |> Map.get(:answers, %{}) |> Map.get(:complete))

      :error ->
        nil
    end
  end

  defp production(_counts, _key, _window), do: nil

  defp others(assigns, keys) do
    for {name, _} = key <- keys do
      %{
        name: name,
        observed: key in assigns.observed,
        over_limit: key in assigns.over_limit,
        production: production(assigns.counts, key, assigns.window)
      }
    end
  end

  defp other_count(%{over_limit: true}, _field), do: "Not recorded: over the limit"
  defp other_count(%{observed: false}, _field), do: "Not observed"
  defp other_count(%{production: nil}, _field), do: "—"
  defp other_count(%{production: p}, field), do: Report.count(Map.fetch!(p, field), p)
end
