defmodule GoodBase.SearchWeb.AdminLive do
  @moduledoc "Read-only status until an operator confirms one repair batch."
  use GoodBaseWeb, :live_view
  alias GoodBase.Search.{Maintenance, Operations}

  @actions %{"reindex" => :reindex, "reconcile" => :reconcile, "retry" => :retry}

  @impl true
  def mount(_, _, socket) do
    {:ok,
     socket
     |> assign(page_title: "Search", confirmation: nil)
     |> stream_configure(:resources, dom_id: &"index-#{&1.resource}")
     |> refresh()}
  end

  defp refresh(socket) do
    check = Maintenance.check()
    blocked = match?({:error, _}, check)

    %{resources: rows, vectors: vectors} =
      if check == {:error, [:missing_migrations]},
        do: %{resources: [], vectors: %{enabled: false, installed: false, models: []}},
        else: Operations.status()

    socket
    |> assign(
      empty: rows == [],
      blocked: blocked,
      embeddings: vectors.enabled,
      no_models: vectors.installed and vectors.models == [],
      confirmation: nil,
      stalled: Enum.any?(rows, &(&1.sync == :async and not &1.drain_running))
    )
    |> stream(:resources, rows, reset: true)
    |> stream(:models, vectors.models,
      reset: true,
      dom_id: &"model-#{Base.url_encode64(&1.id, padding: false)}"
    )
  end

  @impl true
  def handle_event(event, params, socket) do
    if Operations.authorized?(socket.assigns.current_scope) do
      {:noreply, handle_action(event, params, socket)}
    else
      {:noreply, redirect(socket, to: "/dashboard")}
    end
  end

  defp handle_action("refresh", _, socket), do: refresh(socket)
  defp handle_action("cancel", _, socket), do: assign(socket, confirmation: nil)

  defp handle_action(
         "review",
         %{"key" => key, "action" => action},
         %{assigns: %{blocked: false}} = socket
       )
       when is_map_key(@actions, action) do
    assign(socket,
      confirmation: %{key: key, action: @actions[action], label: String.capitalize(action)}
    )
  end

  defp handle_action(
         "confirm",
         _,
         %{assigns: %{confirmation: %{key: key, action: action}}} = socket
       ) do
    with {:ok, _} <- Maintenance.check(),
         {:ok, result} <- Operations.repair(socket.assigns.current_scope, key, action) do
      refresh(socket) |> put_flash(:info, feedback(key, result))
    else
      _ ->
        refresh(socket)
        |> put_flash(
          :error,
          "Repair stopped. Check permissions and run the search checks before retrying."
        )
    end
  end

  defp handle_action(_, _, socket), do: socket

  defp feedback(key, %{finished: true}),
    do: "#{key}: backfill scan complete. Refresh to check publication."

  defp feedback(key, %{finished: false}),
    do: "#{key}: checkpoint saved. Reindex again to continue."

  defp feedback(key, %{requested: n}),
    do: "#{key}: requested #{n} repairs. Refresh to check publication."

  defp model_kind(%{failed: n}) when n > 0, do: "error"
  defp model_kind(%{compatible: false}), do: "warning"
  defp model_kind(%{state: :recovering}), do: "info"
  defp model_kind(_), do: "neutral"

  defp failure_guidance(%{state: :retired, protected_until: deadline}) do
    if deadline && DateTime.after?(deadline, DateTime.utc_now()) do
      "To roll back, fix the cause, reset failed chunks from the release and start rollback before the deadline."
    else
      "Rollback is no longer available for this model."
    end
  end

  defp failure_guidance(%{state: :recovering}),
    do: "Fix the input or provider, then reset failed chunks from the release."

  defp failure_guidance(_),
    do:
      "Fix the input or provider, then reset failed chunks and run reembed from the release. The Retry button only handles documents."

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Search" active={:search}>
      <:actions><.button id="refresh-search" phx-click="refresh" phx-disable-with="Refreshing…">Refresh</.button></:actions>
      <div class="space-y-4">
        <.notice :if={@blocked} kind="error">Repairs are blocked. Run GoodBase.Search.Maintenance.check() on the release and resolve the reported errors.</.notice>
        <.notice :if={@stalled} kind="warning">The indexing drain is stopped on this node. Check the worker before requesting more work.</.notice>
        <p :if={!@embeddings} class="text-sm text-muted">Keyword search only. Embeddings are disabled.</p>
        <.notice :if={@embeddings and @no_models} kind="warning">No embedding model has been staged.</.notice>
        <div id="search-models" phx-update="stream" class="grid gap-3 md:grid-cols-2 empty:hidden">
          <.notice :for={{id, model} <- @streams.models} id={id} kind={model_kind(model)}>
            <:title><span class="normal-case break-all">{model.id}</span> · {model.state}</:title>
            <.progress :if={model.total > 0} id={"#{id}-coverage"} label={if model.state == :recovering, do: "Rollback coverage", else: "Embedded chunks"} value={model.embedded} max={model.total} />
            <p :if={model.total == 0}>No eligible chunks</p>
            <p :if={model.failed > 0} class="mt-2">
              <.status_badge kind="error">{model.failed} failed</.status_badge>
              {failure_guidance(model)}
            </p>
            <p :if={!model.compatible}>Incompatible dimensions or configuration</p>
            <p :if={model.protected_until} class="mt-2">
              {if model.state == :active, do: "Cleanup protection until:", else: "Rollback deadline:"}
              <time datetime={DateTime.to_iso8601(model.protected_until)}>{Calendar.strftime(model.protected_until, "%Y-%m-%d %H:%M:%S UTC")}</time>
            </p>
            <p :if={model.state == :recovering}>Resume rollback from the release. Protection continues until recovery ends, even past the deadline.</p>
          </.notice>
        </div>
        <.table id="search-indexes" rows={@streams.resources} empty={@empty} row_item={fn {_, row} -> row end}>
          <:empty_state><.empty_state title="No search indexes">Register an indexed resource or collection to see its publication status.</.empty_state></:empty_state>
          <:col :let={row} label="Resource">
            <div class="font-mono break-all">{row.resource}</div>
            <div class="text-xs text-muted">{row.sync} · {row.chunks} chunks</div>
          </:col>
          <:col :let={row} label="Coverage">
            <div class="space-y-1">
              <.progress :if={row.documents > 0} id={"coverage-#{row.resource}"} label="Ready" value={row.ready} max={row.documents} />
              <span :if={row.documents == 0}>No documents</span>
              <div :if={row.backfill} id={"scan-#{row.resource}"} class="text-xs text-muted">
                {row.backfill.requested} requested · {if row.backfill.finished_at, do: "Scan complete", else: "Checkpoint saved"}
                <div :if={!row.backfill.finished_at}>Reindex to resume</div>
              </div>
              <div :if={row[:scheduled]} id={"scheduled-#{row.resource}"} class="text-xs text-muted">
                Scheduled: {row.scheduled.phase} · {row.scheduled.requested} requested
                <div>{if row.scheduled.finished_at, do: "Sweep complete", else: "Resumes on the next drain"}</div>
              </div>
            </div>
          </:col>
          <:col :let={row} label="Queue">
            {row.pending} pending · {row.held} held
            <div :if={row.pending_seconds} class="text-xs text-muted">Oldest: {row.pending_seconds}s</div>
            <div class="text-xs text-muted">Pending dependency fanouts: {row.fanouts.pending}</div>
          </:col>
          <:col :let={row} label="Failures">
            <.status_badge :if={row.failed > 0} kind="error">{row.failed} failed</.status_badge>
            <span :if={row.failed == 0}>None</span>
            <div :if={row.expired + row.fanouts.expired > 0}>{row.expired + row.fanouts.expired} expired leases</div>
          </:col>
          <:action :let={row}>
            <.button :for={action <- ~w(reconcile retry reindex)} id={"#{action}-#{row.resource}"} variant="ghost" size="sm" phx-click="review" phx-value-action={action} phx-value-key={row.resource} disabled={@blocked or (action == "retry" and row.failed == 0)} aria-label={"#{String.capitalize(action)} #{row.resource}"}>{String.capitalize(action)}</.button>
          </:action>
        </.table>
      </div>
      <.confirm_dialog :if={@confirmation} id="repair-search" title={"#{@confirmation.label} #{@confirmation.key}?"} confirm_label={@confirmation.label} on_cancel="cancel" on_confirm="confirm" destructive={false}>
        {case @confirmation.action do
          :reindex -> "Scan up to 100 sources from the last checkpoint. A completed scan starts again."
          :retry -> "Give up to 100 failed documents another attempt budget. Fix the cause first."
          :reconcile -> "Repair up to 100 missing, orphaned or outdated documents. Failed attempts stay stopped."
        end}
        This affects all accounts.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end
end
