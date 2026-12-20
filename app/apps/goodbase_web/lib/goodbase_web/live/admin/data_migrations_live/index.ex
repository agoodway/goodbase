defmodule GoodBaseWeb.Admin.DataMigrationsLive.Index do
  @moduledoc "Installation-wide migration progress and revision-bound operator decisions."
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.DataMigration.Operations

  @active [:pending, :running, :retry]

  @impl true
  def mount(_, %{"user_token" => token}, socket) do
    id = socket.assigns.current_scope.user.id

    socket =
      attach_hook(socket, :session, :handle_event, fn _, _, socket ->
        case Accounts.get_user_by_session_token(token) do
          {%{id: ^id, superadmin: true}, _} -> {:cont, socket}
          _ -> {:halt, redirect(socket, to: ~p"/")}
        end
      end)

    {:ok, assign(socket, page_title: "Data migrations", timer: nil, focus_list: false)}
  end

  @impl true
  def handle_params(params, _, socket) do
    page =
      case Integer.parse(page_param(params["page"])) do
        {n, ""} when n in 1..1_000_000 -> n
        _ -> 1
      end

    focus_list =
      is_nil(params["run"]) and
        (not is_nil(socket.assigns[:run]) or
           (is_integer(socket.assigns[:page]) and socket.assigns[:page] != page))

    socket =
      socket
      |> assign(page: page, run_id: params["run"], focus_list: focus_list)
      |> load()

    socket =
      if focus_list, do: push_event(socket, "focus_target", %{id: "runs-heading"}), else: socket

    {:noreply, socket}
  end

  defp page_param(value) when is_binary(value) and byte_size(value) <= 7, do: value
  defp page_param(_), do: "1"

  defp load(socket) do
    a = socket.assigns
    if a.timer, do: Process.cancel_timer(a.timer)
    socket = assign(socket, timer: nil, confirming: false)

    load_page(socket, a)
  end

  defp load_page(socket, %{run_id: nil} = a) do
    case Operations.list(a.current_scope, %{}, a.page) do
      {:ok, runs} ->
        socket
        |> assign(run: nil, empty: runs == [], more: length(runs) == 25 and a.page < 1_000_000)
        |> stream(:runs, runs, reset: true)
        |> schedule(Enum.any?(runs, &(&1.status in @active)))

      _ ->
        redirect(socket, to: ~p"/")
    end
  end

  defp load_page(socket, a) do
    case Operations.get(a.current_scope, a.run_id) do
      {:ok, run} ->
        socket
        |> assign(:run, run)
        |> schedule(run.status in @active and :approve not in run.actions)

      {:error, :not_found} ->
        raise GoodBaseWeb.NotFoundError

      _ ->
        redirect(socket, to: ~p"/")
    end
  end

  defp schedule(socket, active) do
    if active and connected?(socket) do
      assign(socket, :timer, :erlang.start_timer(5000, self(), :refresh))
    else
      socket
    end
  end

  @impl true
  def handle_info({:timeout, ref, :refresh}, %{assigns: %{timer: ref}} = socket),
    do: {:noreply, load(socket)}

  def handle_info({:timeout, _, :refresh}, socket), do: {:noreply, socket}

  @impl true
  def handle_event("refresh", _, socket), do: {:noreply, load(socket)}
  def handle_event("cancel", _, socket), do: {:noreply, assign(socket, :confirming, false)}

  def handle_event("command", %{"action" => name, "revision" => revision} = params, socket) do
    run = socket.assigns.run
    action = run && Enum.find(run.actions, &(to_string(&1) == name))

    cond do
      !action or revision != snapshot(run) ->
        failure(socket, :stale_revision)

      confirm_cleanup?(action, run, socket.assigns.confirming, params) ->
        {:noreply, assign(socket, :confirming, true)}

      true ->
        command = decision(action, run, params)

        case Operations.command(socket.assigns.current_scope, run.id, run.revision, command) do
          {:ok, _} ->
            {:noreply,
             socket
             |> clear_flash()
             |> put_flash(:info, applied_message(action, run))
             |> load()
             |> push_event("focus_target", %{id: "run-title"})}

          {:error, :forbidden} ->
            {:noreply, redirect(socket, to: ~p"/")}

          {:error, reason} ->
            failure(socket, reason)
        end
    end
  end

  defp confirm_cleanup?(:approve, %{phase: "cleanup"}, confirming, params),
    do: not confirming or params["confirm"] != "cleanup"

  defp confirm_cleanup?(_, _, _, _), do: false

  defp snapshot(run), do: "#{run.id}:#{run.revision}"

  defp decision(:approve, run, _),
    do: {:approve, Map.put(run.review, :confirm_cleanup, run.phase == "cleanup")}

  defp decision(:retire, _, params), do: {:retire, params["evidence"]}

  defp decision(:resolve, run, params) do
    result = %{"confirmed" => :confirmed, "not_sent" => :not_sent}[params["result"]]
    {:resolve, run.effect && run.effect.id, result, params["evidence"]}
  end

  defp decision(action, _, _), do: action

  defp applied_message(:pause, _), do: "Run paused."
  defp applied_message(:resume, _), do: "Run resumed."
  defp applied_message(:retry, _), do: "Retry queued."
  defp applied_message(:approve, %{phase: "cleanup"}), do: "Cleanup approved."
  defp applied_message(:approve, _), do: "Run approved."
  defp applied_message(:revoke, _), do: "Approval revoked."
  defp applied_message(:resolve, _), do: "External effect resolved."
  defp applied_message(:retire, _), do: "Run retired."

  defp failure(socket, reason) do
    message =
      case reason do
        :invalid_evidence -> "Enter an evidence reference of up to 4096 bytes."
        :stale_revision -> "This run changed. Review the latest details before trying again."
        :dependency_blocked -> "Complete the required migrations before approving this run."
        _ -> "The action could not be applied. Review the current run and deployment."
      end

    {:noreply, socket |> put_flash(:error, message) |> load()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title={@page_title}
      active={:data_migrations}
    >
      <:actions>
        <.button variant="outline" size="sm" phx-click="refresh" phx-disable-with="Refreshing…">Refresh</.button>
      </:actions>
      <div id="data-migrations-focus" phx-hook=".DataMigrationsFocus">
        <div :if={!@run}>
          <h2 id="runs-heading" class="sr-only" tabindex="-1" phx-mounted={@focus_list && JS.focus()}>
            Data migration runs — Page {@page}
          </h2>
          <.empty_state :if={@empty} id="no-runs" title="No data migrations">
            Runs appear here when a deployment registers work.
          </.empty_state>
          <div id="runs" phx-update="stream" class="space-y-3">
            <.panel :for={{id, run} <- @streams.runs} id={id}>
              <div class="flex flex-wrap items-center justify-between gap-3">
                <.summary run={run} />
                <.button
                  patch={"/admin/data-migrations?page=#{@page}&run=#{run.id}"}
                  variant="outline"
                  size="sm"
                  aria-label={"Inspect #{run.owner} v#{run.version} on #{run.release}"}
                >Inspect</.button>
              </div>
            </.panel>
          </div>
          <div :if={@page > 1 or @more} class="mt-4 flex items-center gap-3">
            <.button
              :if={@page > 1}
              patch={"/admin/data-migrations?page=#{@page-1}"}
              variant="outline"
            >Previous</.button>
            Page {@page}
            <.button :if={@more} patch={"/admin/data-migrations?page=#{@page+1}"} variant="outline">Next</.button>
          </div>
        </div>
        <div :if={@run} class="space-y-4">
          <.button
            patch={"/admin/data-migrations?page=#{@page}"}
            variant="ghost"
            size="sm"
            icon="hero-arrow-left"
          >All runs</.button>
          <.panel>
            <.summary run={@run} detail />
            <p :if={@run.diagnostic} class="mt-2">{@run.diagnostic}</p>
            <p class="mt-2 font-mono text-xs text-muted break-all">
              Run {@run.id} · Revision {@run.revision}
            </p>
            <div class="mt-3 flex flex-wrap gap-2">
              <.button
                :for={action <- @run.actions -- [:approve, :retire, :resolve]}
                id={action}
                variant="outline"
                size="sm"
                phx-click="command"
                phx-value-action={action}
                phx-value-revision={snapshot(@run)}
                phx-disable-with="Saving…"
              >{label(action)}</.button>
            </div>
          </.panel>
          <.panel :if={@run.review || @run.approval} title="Approval">
            <p :if={@run.review} class="break-words">{@run.review.summary}</p>
            <p :if={@run.review && @run.review.financial} class="font-mono text-xs break-all">
              Review digest {@run.review.input_digest}
            </p>
            <p :if={@run.approval} class="text-sm break-all">
              Approved by {@run.approval.actor_id} at {stamp(@run.approval.approved_at)}. {if @run.approval.revoked_at,
                do: "Revoked at #{stamp(@run.approval.revoked_at)}",
                else: "Expires at #{stamp(@run.approval.expires_at)}"}
            </p>
            <.button
              :if={:approve in @run.actions}
              id="approve"
              class="mt-3"
              phx-click="command"
              phx-value-action="approve"
              phx-value-revision={snapshot(@run)}
              phx-disable-with="Reviewing…"
            >
              {if @run.phase == "cleanup", do: "Approve cleanup", else: "Approve"}
            </.button>
          </.panel>
          <.confirm_dialog
            :if={@confirming}
            id="cleanup"
            title="Approve cleanup?"
            confirm_label="Approve cleanup"
            on_cancel="cancel"
            on_confirm={
              JS.push("command",
                value: %{action: "approve", revision: snapshot(@run), confirm: "cleanup"}
              )
            }
          >
            Cleanup for {@run.owner} v{@run.version} on {@run.release} may permanently remove data. Confirm that older releases no longer need it.
          </.confirm_dialog>
          <.panel :if={@run.effect} title="Pending external effect" id="effect">
            <p class="break-all">
              {label(@run.effect.state)} · Attempt {@run.effect.attempt} · {@run.effect.id}
            </p>
            <.evidence_form :if={:resolve in @run.actions} action="resolve" run={@run} />
          </.panel>
          <.panel title="Recent history">
            <.table id="history" rows={@run.history}>
              <:col :let={event} label="Revision">{event.revision}</:col>
              <:col :let={event} label="Action">{label(event.action)}</:col>
              <:col :let={event} label="Status">{label(event.status)}</:col>
              <:col :let={event} label="Actor">{event.actor_id || "System"}</:col>
              <:col :let={event} label="Time">{stamp(event.inserted_at)}</:col>
            </.table>
          </.panel>
          <.panel :if={:retire in @run.actions} title="Retire run">
            Retiring stops future attempts. It does not undo completed work.
            <.evidence_form action="retire" run={@run} />
          </.panel>
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".DataMigrationsFocus">
        export default {
          mounted() {
            this.handleEvent("focus_target", ({ id }) => {
              requestAnimationFrame(() => document.getElementById(id)?.focus());
            });
          }
        };
      </script>
    </Layouts.admin>
    """
  end

  attr :run, :map, required: true
  attr :detail, :boolean, default: false

  defp summary(assigns) do
    ~H"""
    <div class="min-w-0 space-y-1 text-sm">
      <div class="flex flex-wrap items-center gap-2">
        <h2
          class="font-semibold break-all"
          id={@detail && "run-title"}
          tabindex={@detail && "-1"}
          phx-mounted={@detail && JS.focus()}
        >
          {@run.owner} v{@run.version}
        </h2>
        <.status_badge kind={kind(@run.status)}>{label(@run.status)}</.status_badge>
      </div>
      <p class="break-all font-mono text-xs">
        {@run.environment} / {@run.release} · {label(@run.phase)}
      </p>
      <p>
        {@run.progress}{if @run.total, do: " of #{@run.total}"} processed · Attempt {@run.attempts}
      </p>
      <p class="text-xs text-muted">Updated {stamp(@run.updated_at)}</p>
    </div>
    """
  end

  defp evidence_form(assigns) do
    ~H"""
    <.form for={%{}} id={@action} phx-submit="command" class="mt-3 space-y-3">
      <.input type="hidden" name="action" value={@action} />
      <.input type="hidden" name="revision" value={snapshot(@run)} />
      <.input
        :if={@action == "resolve"}
        type="select"
        name="result"
        id="result"
        label="Verified outcome"
        options={[
          {"Delivery confirmed", "confirmed"},
          {"Not sent — allow another attempt", "not_sent"}
        ]}
        prompt="Choose an outcome"
        required
        value=""
      />
      <.input
        name="evidence"
        id={"#{@action}-evidence"}
        label="Evidence reference"
        required
        maxlength="4096"
        value=""
        hint="Use an incident reference. Keep sensitive details in the incident record."
      />
      <.form_actions>
        <.button type="submit" variant="outline" phx-disable-with="Saving…">{if @action == "resolve",
          do: "Resolve effect",
          else: "Retire run"}</.button>
      </.form_actions>
    </.form>
    """
  end

  defp kind(status) when status in [:failed, :needs_review], do: "error"
  defp kind(status) when status in [:completed, :running], do: "primary"
  defp kind(_), do: "neutral"
  defp label(value), do: value |> to_string() |> String.replace("_", " ") |> String.capitalize()
  defp stamp(time), do: Calendar.strftime(time, "%Y-%m-%d %H:%M:%S UTC")
end
