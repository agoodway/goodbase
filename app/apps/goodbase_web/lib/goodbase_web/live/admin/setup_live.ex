defmodule GoodBaseWeb.Admin.SetupLive do
  @moduledoc """
  Superadmin setup checklist (`/admin/setup`).

  Lists the steps of every `GoodBase.Setup` provider, grouped by provider.
  Opening the page and the Refresh button run `GoodBase.Setup.refresh/0`, so
  the admin banner sees the result too. An `:auto` step gets a Fix it button
  that runs `GoodBase.Setup.run/4` and refreshes.

  `on_mount(:banner, ...)` is registered in `config :goodbase_web,
  :admin_on_mount`. It counts `GoodBase.Setup.banner_pending/0` once per admin
  mount, using local reads only, and keeps the count in
  `current_scope.assigns.setup_pending` for `GoodBaseWeb.Layouts.admin/1`.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Settings
  alias GoodBase.Settings.Catalog
  alias GoodBase.Setup
  alias GoodBaseWeb.Format

  @interval_key "setup:recheck_interval_minutes"
  @default_interval 15
  @pg_cron_doc "https://github.com/agoodway/goodbase/blob/main/docs/setup-checks.md#hosts-without-pg_cron"

  @doc false
  def on_mount(:banner, _params, _session, socket) do
    scope = socket.assigns.current_scope
    count = length(Setup.banner_pending())

    {:cont,
     Phoenix.Component.assign(socket, :current_scope, %{
       scope
       | assigns: Map.put(scope.assigns, :setup_pending, count)
     })}
  end

  @impl true
  def mount(_params, _session, socket) do
    interval = recheck_interval()
    cached = Setup.cached()

    socket =
      assign(socket,
        page_title: "Setup",
        interval: interval,
        stale?: stale?(cached.checked_at, interval),
        pg_cron_doc: @pg_cron_doc
      )

    # The first render shows the saved results; the connected mount runs the
    # checks, so opening the page makes one round of remote calls, not two.
    if connected?(socket),
      do: {:ok, refresh(socket)},
      else: {:ok, assign(socket, report: cached.report, checked_at: cached.checked_at)}
  end

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, refresh(socket)}

  def handle_event("run", %{"provider" => provider, "step" => step_id}, socket) do
    case Enum.find(socket.assigns.report, &(Atom.to_string(&1.key) == provider)) do
      nil ->
        {:noreply, put_flash(socket, :error, "That setup step no longer exists.")}

      %{key: key} ->
        case Setup.run(socket.assigns.current_scope, key, step_id, %{}) do
          :ok ->
            {:noreply, socket |> refresh() |> put_flash(:info, "Step fixed.")}

          {:error, reason} ->
            {:noreply, socket |> refresh() |> put_flash(:error, run_error(reason))}
        end
    end
  end

  defp refresh(socket),
    do: assign(socket, report: Setup.refresh(), checked_at: DateTime.utc_now())

  defp run_error(:unauthorized), do: "Only superadmins can run setup steps."
  defp run_error(:unknown_step), do: "That step can no longer be fixed automatically."
  defp run_error(reason) when is_binary(reason), do: "Fix it failed: #{reason}"
  defp run_error(_reason), do: "Fix it failed."

  # Reads the interval setting, or its config path and default while the
  # setting is not in the catalog.
  defp recheck_interval do
    case Catalog.fetch(@interval_key) do
      {:ok, setting} ->
        Settings.value(setting)

      :error ->
        :goodbase
        |> Application.get_env(Setup, [])
        |> Keyword.get(:recheck_interval_minutes, @default_interval)
    end
  end

  defp stale?(nil, _interval), do: false
  defp stale?(_checked_at, interval) when interval <= 0, do: false

  defp stale?(checked_at, interval),
    do: DateTime.diff(DateTime.utc_now(), checked_at, :minute) > interval * 3

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Setup" active={:setup}>
      <:actions>
        <.button
          id="setup-refresh"
          phx-click="refresh"
          variant="ghost"
          size="sm"
          icon="hero-arrow-path-mini"
        >
          Refresh
        </.button>
      </:actions>

      <p id="setup-intro" class="text-sm text-muted">
        <span id="setup-interval">
          {if @interval > 0,
            do:
              ngettext(
                "Background check every minute.",
                "Background check every %{count} minutes.",
                @interval
              ),
            else: "Background check off."}
        </span>
        Last checked
        <span id="setup-checked-at" class="font-mono text-xs">
          {Format.timestamp(@checked_at, empty: "never")}
        </span>
      </p>

      <.notice :if={@stale?} id="setup-stale" kind="warning">
        <:title>The background check isn't running</:title>
        The last saved check is older than three intervals. Hosts without pg_cron must
        run the check from an external scheduler.
        <.link href={@pg_cron_doc} class="ui-link">Read how to schedule it</.link>
      </.notice>

      <.empty_state
        :if={@report == []}
        id="setup-empty"
        icon="hero-clipboard-document-check"
        title="Nothing to set up"
      >
        Optional apps and plugins list their setup steps here once they are enabled.
      </.empty_state>

      <.panel
        :for={provider <- @report}
        id={"setup-#{provider.key}"}
        title={provider.label}
        icon="hero-clipboard-document-check"
      >
        <.table
          id={"setup-#{provider.key}-steps"}
          rows={provider.steps}
          row_id={&"setup-#{provider.key}-#{&1.id}"}
        >
          <:col :let={step} label="Step">
            <div class="font-medium">{step.label}</div>
            <p :if={step.detail} class="mt-0.5 text-xs text-muted">{step.detail}</p>
          </:col>
          <:col :let={step} label="Status">
            <div class="flex flex-wrap items-center gap-1.5">
              <.status_badge kind={status_kind(step.status)} dot>
                {status_label(step.status)}
              </.status_badge>
              <.tag :if={!step.required}>Optional</.tag>
            </div>
          </:col>
          <:action :let={step}>
            <.button
              :if={step.action == :auto and step.status != :done}
              id={"setup-run-#{provider.key}-#{step.id}"}
              phx-click="run"
              phx-value-provider={provider.key}
              phx-value-step={step.id}
              phx-disable-with="Fixing…"
              variant="primary"
              size="sm"
            >
              Fix it
            </.button>
            <.button
              :if={match?({:link, _}, step.action) and step.status != :done}
              navigate={elem(step.action, 1)}
              variant="outline"
              size="sm"
            >
              Open
            </.button>
          </:action>
        </.table>
      </.panel>
    </Layouts.admin>
    """
  end

  defp status_kind(:done), do: "primary"
  defp status_kind(:error), do: "error"
  defp status_kind(_status), do: "neutral"

  defp status_label(:done), do: "Done"
  defp status_label(:todo), do: "To do"
  defp status_label(:blocked), do: "Blocked"
  defp status_label(:error), do: "Error"
  defp status_label(:unknown), do: "Not checked"
end
