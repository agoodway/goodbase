defmodule GoodBase.RuntimeWeb.UnitExamples do
  @moduledoc """
  The examples panel on a unit's page, set by `config :goodbase_web,
  :unit_examples`. A superadmin names a recorded account, because each read
  covers one account and is recorded in the ledger. Nothing is read before.

  "Runtime is off", "no examples" and "events were skipped" each say so.

  Each search gets an ID, and its first page, later pages and any example it
  opens run under that ID. A result whose ID isn't the current search's is
  dropped, so a late page or example never lands on a newer search or account.
  """
  use GoodBaseWeb, :live_component

  alias GoodBase.Instrumentation
  alias GoodBase.Runtime.Production.Access.Approvals
  alias GoodBase.Runtime.Production.{Examples, OperationDetail}
  alias GoodBaseWeb.Format

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       window: nil,
       slug: "",
       build: "",
       outcome: "",
       accounts: [],
       account: nil,
       account_error: nil,
       search_id: nil,
       search: nil,
       more_error: nil,
       detail: nil,
       source: Application.get_env(:goodbase_runtime, :unit_examples_source, Examples)
     )}
  end

  @impl true
  def update(assigns, socket) do
    moved? = socket.assigns.window not in [nil, assigns.window]
    builds = Examples.builds(assigns.builds)

    socket =
      socket
      |> assign(Map.take(assigns, [:id, :operation, :window, :current_scope]))
      |> assign(
        status: Examples.status(assigns.operation),
        builds: builds,
        labelled?: Instrumentation.build_id() in builds,
        build: if(socket.assigns.build in builds, do: socket.assigns.build, else: "")
      )

    {:ok, if(moved? and socket.assigns.account, do: search(socket), else: socket)}
  end

  @impl true
  def handle_event("change", %{"account" => slug} = params, socket) when is_binary(slug) do
    accounts =
      case Approvals.accounts(socket.assigns.current_scope, slug) do
        {:ok, accounts} -> accounts
        _ -> []
      end

    {:noreply, socket |> assign(accounts: accounts, slug: slug) |> filter(params)}
  end

  def handle_event("search", %{"account" => slug} = params, socket) when is_binary(slug) do
    socket = socket |> assign(slug: slug, account_error: nil) |> filter(params)

    case Approvals.account(socket.assigns.current_scope, String.trim(slug)) do
      {:ok, account} ->
        {:noreply, socket |> assign(:account, account) |> search()}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           account: nil,
           search_id: nil,
           search: nil,
           detail: nil,
           account_error: account_error(reason)
         )}
    end
  end

  def handle_event("more", _params, %{assigns: %{search: {:ok, %{next: next} = search}}} = socket)
      when is_binary(next) do
    %{search_id: id, source: source} = socket.assigns
    {:noreply, start_async(socket, {:more, id}, fn -> source.more(search) end)}
  end

  def handle_event("open", %{"id" => id}, %{assigns: %{account: %{} = account}} = socket)
      when is_binary(id) do
    %{current_scope: scope, search_id: search_id, source: source} = socket.assigns

    {:noreply,
     socket
     |> assign(:detail, :loading)
     |> start_async({:detail, search_id}, fn -> source.open(scope, account.id, id) end)}
  end

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, :detail, nil)}
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # Anything but a listed choice searches them all.
  defp filter(socket, params) do
    assign(socket,
      build: if(params["build"] in socket.assigns.builds, do: params["build"], else: ""),
      outcome:
        if(params["outcome"] in OperationDetail.outcomes(), do: params["outcome"], else: "")
    )
  end

  defp search(socket) do
    %{
      current_scope: scope,
      account: account,
      operation: operation,
      window: window,
      source: source
    } = socket.assigns

    chosen = %{"build" => socket.assigns.build, "outcome" => socket.assigns.outcome}
    filters = Map.reject(chosen, fn {_, value} -> value == "" end)

    id = System.unique_integer([:monotonic])

    socket
    |> assign(search_id: id, search: :loading, more_error: nil, detail: nil)
    |> start_async({:search, id}, fn ->
      source.search(scope, account, operation, filters, latest(window))
    end)
  end

  # The page's window stays put until it is refreshed, and ends a minute early
  # for its counts. A search covers the same length up to the last closed minute.
  defp latest(window) do
    to = %{DateTime.utc_now(:second) | second: 0}
    %{from: DateTime.add(to, DateTime.diff(window.from, window.to)), to: to}
  end

  # Anything an earlier search started arrives too late to show.
  @impl true
  def handle_async({_name, id}, _result, %{assigns: %{search_id: current}} = socket)
      when id != current,
      do: {:noreply, socket}

  def handle_async({:search, _}, {:ok, result}, socket),
    do: {:noreply, assign(socket, :search, result)}

  def handle_async({:more, _}, {:ok, {:ok, search}}, socket),
    do: {:noreply, assign(socket, search: {:ok, search}, more_error: nil)}

  def handle_async({:more, _}, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, :more_error, more_error(reason))}

  # Closing the dialog while it loads must not open it again.
  def handle_async({:detail, _}, _result, %{assigns: %{detail: nil}} = socket),
    do: {:noreply, socket}

  def handle_async({:detail, _}, {:ok, result}, socket),
    do: {:noreply, assign(socket, :detail, result)}

  def handle_async({:more, _}, {:exit, _}, socket),
    do: {:noreply, assign(socket, :more_error, more_error(:store_unavailable))}

  def handle_async({name, _}, {:exit, _}, socket),
    do: {:noreply, assign(socket, name, {:error, :store_unavailable})}

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.panel title="Slow and failed examples">
        <.off :if={@status != :ok} status={@status} operation={elem(@operation, 0)} />
        <div :if={@status == :ok} class="space-y-4">
          <p class="text-sm text-muted">
            Runtime keeps some slow or failed page events for a day, without form values, emails or error text. Choose an account to read its examples. Each read is logged with your name.
          </p>
          <form
            id="unit-examples-form"
            phx-change="change"
            phx-submit="search"
            phx-target={@myself}
            class="grid items-start gap-3 sm:grid-cols-2 lg:grid-cols-[1fr_1fr_1fr_auto]"
          >
            <.input
              id="unit-examples-account"
              name="account"
              value={@slug}
              label="Account"
              list="unit-examples-accounts"
              autocomplete="off"
              placeholder="Account slug"
              phx-debounce="200"
              errors={List.wrap(@account_error)}
              required
            />
            <datalist id="unit-examples-accounts">
              <option :for={account <- @accounts} value={account.slug}>{account.name}</option>
            </datalist>
            <.input
              id="unit-examples-build"
              type="select"
              name="build"
              value={@build}
              label="Build"
              options={[{"Any build", ""} | @builds]}
            />
            <.input
              id="unit-examples-outcome"
              type="select"
              name="outcome"
              value={@outcome}
              label="Outcome"
              options={[{"Any outcome", ""} | Enum.map(OperationDetail.outcomes(), &{String.capitalize(&1), &1})]}
            />
            <.button id="unit-examples-search" variant="primary" class="lg:mt-7">
              Find examples
            </.button>
          </form>
          <.notice :if={not @labelled?} id="unit-examples-no-label" kind="warning">
            The running build has no label, so Runtime can't time this operation on it. Set GOODBASE_BUILD_ID when you compile the release.
          </.notice>
          <.results
            search={@search}
            account={@account}
            more_error={@more_error}
            window={@window}
            myself={@myself}
          />
        </div>
      </.panel>

      <.editor_dialog
        :if={@detail}
        id="unit-example"
        title="Example"
        on_cancel={JS.push("close", target: @myself)}
        size="lg"
      >
        <.detail detail={@detail} />
      </.editor_dialog>
    </div>
    """
  end

  attr(:status, :any, required: true)
  attr(:operation, :string, required: true)

  defp off(%{status: {:error, :off}} = assigns) do
    ~H"""
    <div id="unit-examples-off">
      <p class="font-semibold">Runtime is off</p>
      <p class="text-sm text-muted">
        This server isn't recording examples. Runtime records them only in a release, once an operator turns it on. See docs/runtime/production.md.
      </p>
    </div>
    """
  end

  defp off(assigns) do
    ~H"""
    <div id="unit-examples-not-captured">
      <p class="font-semibold">Runtime doesn't record this unit</p>
      <p class="text-sm text-muted">
        No recorded account captures <span class="font-mono">{@operation}</span>. An operator can capture the unit if a page event runs it and it has one operation. See docs/runtime/production.md.
      </p>
    </div>
    """
  end

  attr(:search, :any, required: true)
  attr(:account, :any, required: true)
  attr(:more_error, :string, default: nil)
  attr(:window, :map, required: true)
  attr(:myself, :any, required: true)

  defp results(%{search: nil} = assigns), do: ~H""

  defp results(%{search: :loading} = assigns) do
    ~H"""
    <div id="unit-examples-loading" class="space-y-2" role="status">
      <.skeleton class="h-5 w-56" />
      <.skeleton class="w-72" />
      <span class="sr-only">Loading examples</span>
    </div>
    """
  end

  defp results(%{search: {:error, reason}} = assigns) do
    assigns = assign(assigns, :message, error(reason))

    ~H"""
    <.notice id="unit-examples-error" kind="error">{@message}</.notice>
    """
  end

  defp results(%{search: {:ok, found}} = assigns) do
    assigns = assign(assigns, found: found, skipped: skipped(found), gaps: gaps(found))

    ~H"""
    <.notice :if={@skipped} id="unit-examples-skipped" kind="warning">{@skipped}</.notice>
    <div :if={@found.examples == []} id="unit-examples-empty">
      <p class="font-semibold">{empty_title(@found)}</p>
      <p class="text-sm text-muted">{empty_detail(@found, @account, @window)}</p>
    </div>
    <.table
      :if={@found.examples != []}
      id="unit-examples-table"
      rows={@found.examples}
      row_id={&"example-#{&1["incident_id"]}"}
    >
      <:col :let={row} label="Finished (UTC)">
        <span class="whitespace-nowrap font-mono text-xs">{time(row["operation"]["completed_at"])}</span>
      </:col>
      <:col :let={row} label="Outcome">{String.capitalize(row["operation"]["outcome"])}</:col>
      <:col :let={row} label="Build">
        <span class="break-all font-mono text-xs">{row["operation"]["build_id"]}</span>
      </:col>
      <:col :let={row} label="Operation">
        <span class="font-mono tabular-nums">{ms(row["operation"]["duration_us"])}</span>
      </:col>
      <:col :let={row} label="Whole page event">
        <span class="font-mono tabular-nums">{ms(row["duration_us"])}</span>
      </:col>
      <:action :let={row}>
        <.button
          id={"open-#{row["incident_id"]}"}
          type="button"
          size="sm"
          variant="outline"
          phx-click="open"
          phx-value-id={row["incident_id"]}
          phx-target={@myself}
          aria-label={"Open the example from #{time(row["operation"]["completed_at"])}"}
        >
          Open
        </.button>
      </:action>
    </.table>
    <p :for={gap <- @gaps} class="text-xs text-muted" data-gap>{gap}</p>
    <.notice :if={@more_error} id="unit-examples-more-error" kind="error">{@more_error}</.notice>
    <.button
      :if={@found.next}
      id="unit-examples-more"
      type="button"
      size="sm"
      variant="outline"
      phx-click="more"
      phx-target={@myself}
    >
      Show more
    </.button>
    """
  end

  attr(:detail, :any, required: true)

  defp detail(%{detail: :loading} = assigns) do
    ~H"""
    <p id="unit-example-loading" role="status"><.spinner /> Loading the example</p>
    """
  end

  defp detail(%{detail: {:error, reason}} = assigns) do
    assigns = assign(assigns, :message, error(reason))

    ~H"""
    <.notice id="unit-example-error" kind="error">{@message}</.notice>
    """
  end

  defp detail(%{detail: {:ok, data}} = assigns) do
    assigns =
      assign(assigns, data: data, started: data["started_at"], longest: longest(data["events"]))

    ~H"""
    <div id="unit-example-detail" class="space-y-4">
      <.stats>
        <:stat label="Page event">{ms(@data["duration_us"])}</:stat>
        <:stat label="Database queries">{@data["db"]["observed_queries"]}</:stat>
        <:stat label="Time in queries">{ms(@data["db"]["query_time_us"])}</:stat>
        <:stat label="Longest listed query">{ms(@longest)}</:stat>
      </.stats>
      <p class="text-sm text-muted">
        <span class="font-mono">{@data["action"]}</span>
        finished at {time(@data["ended_at"])} UTC on release <span class="font-mono">{@data["release_id"]}</span>.
      </p>
      <.table id="unit-example-events" rows={@data["events"]} row_id={&"event-#{&1["seq"]}"}>
        <:col :let={event} label="Finished after">
          <span class="font-mono tabular-nums">{offset(event["at"], @started)}</span>
        </:col>
        <:col :let={event} label="What happened">
          <span class={longest?(event, @longest) && "font-semibold"}>{event_label(event)}</span>
        </:col>
        <:col :let={event} label="Took">
          <span class={["font-mono tabular-nums", longest?(event, @longest) && "font-semibold"]}>
            {ms(event["duration_us"])}
          </span>
        </:col>
      </.table>
    </div>
    """
  end

  defp empty_title(%{captures?: false}), do: "Not recorded for this account"
  defp empty_title(_), do: "No examples"

  defp empty_detail(%{captures?: false}, account, _window),
    do: "Runtime records #{account.name}, but not this operation."

  defp empty_detail(_, account, window),
    do:
      "Runtime kept none for #{account.name} with these filters in the #{window.label}. Only slow or failed page events are kept, so a refused or invalid call usually leaves none."

  defp skipped(%{skipped: counts, gaps: gaps, limits: limits}) do
    cond do
      is_map(counts) and counts != %{} ->
        total = counts |> Map.values() |> Enum.sum()

        Enum.join(
          [
            "#{events(total)} not kept in this window."
            | Enum.flat_map(reasons(limits), &why(&1, counts))
          ],
          " "
        )

      "dropped" in gaps ->
        "Some examples in this window were dropped."

      true ->
        nil
    end
  end

  defp events(1), do: "1 slow or failed event from this account was"
  defp events(n), do: "#{n} slow or failed events from this account were"

  defp why({codes, text}, counts),
    do: if(Enum.any?(codes, &is_map_key(counts, &1)), do: [text], else: [])

  # The ledger doesn't say whether the account or the shared limit was reached.
  defp reasons(limits) do
    [
      {["rate_limited"],
       "The hourly limit was reached: #{limits.account_captures_per_hour} new examples for one account and #{limits.deployment_captures_per_hour} for all accounts together."},
      {["quota"],
       "Storage was full: #{limits.account_incidents} examples for one account and #{limits.deployment_incidents} for all accounts together."},
      {["cooldown"], "Runtime keeps at most one similar event a minute."},
      {~w(capacity collector_overflow overload expired), "Runtime was too busy for some of them."}
    ]
  end

  # Every search is a sample, which the introduction already says.
  defp gaps(%{gaps: codes}) do
    for {code, text} <- [
          {"expired", "Part of this window is older than Runtime keeps examples."},
          {"source_absent", "Some events were stored without this operation's timing."},
          {"incomplete", "Some examples may be missing. Search again in a minute."},
          {"clock_uncertainty", "Some times may be slightly off, because a server clock changed."}
        ],
        code in codes,
        do: text
  end

  defp account_error(:not_recorded),
    do: "Runtime doesn't record an active account with this slug."

  defp account_error(:disabled), do: "Runtime is off."
  defp account_error(:forbidden), do: "You need superadmin access."
  defp account_error(_), do: "The database didn't answer. Try again."

  defp more_error(reason) when reason in [:forbidden, :invalid_request],
    do: "A search lasts one minute. Choose Find examples to start again."

  defp more_error(reason), do: error(reason)

  defp error(:off), do: "Runtime stopped on this server."
  defp error(:forbidden), do: "You need superadmin access to an active, recorded account."
  defp error(:not_found), do: "This example is gone. Runtime keeps examples for a day."
  defp error(:rate_limited), do: "Too many reads this minute. Wait a minute and try again."
  defp error(:audit_unavailable), do: "The read couldn't be logged, so nothing was shown."

  defp error(:incompatible_version),
    do: "This example was stored by another version and can't be read."

  defp error(_), do: "Runtime didn't answer in time. Try again."

  defp event_label(%{"kind" => "db.query"}), do: "Database query"
  defp event_label(%{"phase" => "start"}), do: "Page event started"
  defp event_label(%{"phase" => "stop"}), do: "Page event finished"
  defp event_label(%{"phase" => "exception"}), do: "Page event crashed"

  defp longest(events) do
    for(%{"kind" => "db.query", "duration_us" => us} <- events, us, do: us)
    |> Enum.max(fn -> nil end)
  end

  defp longest?(event, longest),
    do: event["kind"] == "db.query" and longest != nil and event["duration_us"] == longest

  defp offset(_at, nil), do: "—"

  defp offset(at, started) do
    {:ok, at, 0} = DateTime.from_iso8601(at)
    {:ok, started, 0} = DateTime.from_iso8601(started)
    ms(max(DateTime.diff(at, started, :microsecond), 0))
  end

  defp time(iso) do
    {:ok, at, 0} = DateTime.from_iso8601(iso)
    at |> Format.timestamp() |> String.replace_suffix(" UTC", "")
  end

  defp ms(nil), do: "—"
  defp ms(us) when us < 10_000, do: "#{Float.round(us / 1_000, 1)} ms"
  defp ms(us), do: "#{round(us / 1_000)} ms"
end
