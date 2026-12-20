defmodule GoodBase.IssuesWeb.Admin.ErrorsLive.Show do
  @moduledoc """
  Detail view for a single grouped error, showing its metadata, status controls,
  recent occurrences, formatted stacktrace, scrubbed context, and link to
  correlated entries in `/admin/debug-log`.
  """
  use GoodBaseWeb, :live_view

  import GoodBase.IssuesWeb.Admin.ErrorsLive.Index,
    only: [error_status_badge: 1, format_time: 1, source_label: 1]

  alias GoodBase.Accounts
  alias GoodBase.Issues
  alias GoodBase.Issues.Fingerprint

  @occurrence_limit 20

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case Issues.get_error(id) do
      {:ok, error} ->
        occurrences = Issues.list_occurrences(error.id, limit: @occurrence_limit)

        {:ok,
         socket
         |> assign(
           page_title: error.kind,
           error: error,
           occurrences: occurrences,
           occ_cursor: next_occ_cursor(occurrences),
           confirm_delete?: false
         )
         |> select_occurrence(List.first(occurrences))}

      {:error, :not_found} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  @impl true
  def handle_event("toggle-status", _params, socket) do
    result =
      if socket.assigns.error.status == "resolved",
        do: Issues.reopen_error(socket.assigns.error),
        else: Issues.resolve_error(socket.assigns.error)

    case result do
      {:ok, updated} ->
        {:noreply, assign(socket, :error, updated)}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Could not update error status.")}
    end
  end

  @impl true
  def handle_event("toggle-mute", _params, socket) do
    case Issues.set_muted(socket.assigns.error, not socket.assigns.error.muted) do
      {:ok, updated} ->
        {:noreply, assign(socket, :error, updated)}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Could not update mute state.")}
    end
  end

  @impl true
  def handle_event("select-occurrence", %{"id" => occ_id}, socket) do
    case Enum.find(socket.assigns.occurrences, &(&1.id == occ_id)) do
      nil -> {:noreply, socket}
      occurrence -> {:noreply, select_occurrence(socket, occurrence)}
    end
  end

  @impl true
  def handle_event("load-more-occurrences", _params, socket) do
    case socket.assigns.occ_cursor do
      nil ->
        {:noreply, socket}

      cursor ->
        more =
          Issues.list_occurrences(socket.assigns.error.id,
            before: cursor,
            limit: @occurrence_limit
          )

        {:noreply,
         assign(socket,
           occurrences: socket.assigns.occurrences ++ more,
           occ_cursor: next_occ_cursor(more)
         )}
    end
  end

  @impl true
  def handle_event("request-delete", _params, socket) do
    {:noreply, assign(socket, :confirm_delete?, true)}
  end

  @impl true
  def handle_event("cancel-delete", _params, socket) do
    {:noreply, assign(socket, :confirm_delete?, false)}
  end

  @impl true
  def handle_event("confirm-delete", _params, socket) do
    case Issues.delete_error(socket.assigns.error) do
      {:ok, _deleted} ->
        {:noreply,
         socket
         |> put_flash(:info, "Error deleted.")
         |> push_navigate(to: ~p"/admin/errors")}

      {:error, _changeset} ->
        {:noreply,
         socket
         |> assign(:confirm_delete?, false)
         |> put_flash(:error, "Could not delete error.")}
    end
  end

  defp next_occ_cursor(occurrences) when length(occurrences) == @occurrence_limit do
    last = List.last(occurrences)
    {last.inserted_at, last.id}
  end

  defp next_occ_cursor(_occurrences), do: nil

  defp select_occurrence(socket, nil) do
    assign(socket,
      selected: nil,
      account_name: nil,
      user_email: nil,
      stacktrace_frames: [],
      stacktrace_text: "",
      context_json: "{}"
    )
  end

  defp select_occurrence(socket, occurrence) do
    account_name =
      case occurrence.account_id do
        nil -> nil
        id -> Accounts.account_names([id])[id]
      end

    user_email = lookup_user_email(occurrence.user_id)
    frames = parse_stacktrace_frames(occurrence.stacktrace)

    assign(socket,
      selected: occurrence,
      account_name: account_name,
      user_email: user_email,
      stacktrace_frames: frames,
      stacktrace_text: Enum.map_join(frames, "\n", & &1.text),
      context_json: Jason.encode!(occurrence.context || %{}, pretty: true)
    )
  end

  defp lookup_user_email(nil), do: nil

  defp lookup_user_email(user_id) do
    case Accounts.get_user(user_id) do
      %{email: email} when is_binary(email) -> email
      _missing -> nil
    end
  end

  defp parse_stacktrace_frames(%{"lines" => lines}) when is_list(lines) and lines != [] do
    Enum.map(lines, fn frame ->
      %{
        text: format_frame(frame),
        in_app?: Fingerprint.in_app_frame?(frame)
      }
    end)
  end

  defp parse_stacktrace_frames(_other), do: []

  defp format_frame(line) when is_binary(line), do: line

  defp format_frame(%{"module" => mod, "function" => fun, "arity" => arity} = frame)
       when is_binary(mod) and is_binary(fun) do
    call = if is_integer(arity), do: "#{mod}.#{fun}/#{arity}", else: "#{mod}.#{fun}"
    loc = format_frame_location(frame["file"], frame["line"])
    app = if is_binary(frame["application"]), do: "(#{frame["application"]}) ", else: ""
    "#{app}#{call}#{loc}"
  end

  defp format_frame(%{"function" => fun} = frame) when is_binary(fun) and fun != "" do
    loc = format_frame_location(frame["file"], frame["line"])
    "#{fun}#{loc}"
  end

  defp format_frame(other), do: inspect(other)

  defp format_frame_location(file, line) when is_binary(file) and is_integer(line),
    do: " — #{file}:#{line}"

  defp format_frame_location(file, _line) when is_binary(file) and file != "",
    do: " — #{file}"

  defp format_frame_location(_file, _line), do: ""

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title={@error.kind}
      active={:errors}
    >
      <:actions>
        <.button
          id="issues-error-back"
          navigate={~p"/admin/errors"}
          variant="ghost"
          size="sm"
          icon="hero-arrow-left-mini"
        >
          All errors
        </.button>
        <.button
          id="issues-error-toggle-status"
          type="button"
          variant="primary"
          size="sm"
          phx-click="toggle-status"
        >
          {if @error.status == "resolved", do: "Reopen", else: "Resolve"}
        </.button>
        <.button
          id="issues-error-toggle-mute"
          type="button"
          variant="soft"
          size="sm"
          phx-click="toggle-mute"
        >
          {if @error.muted, do: "Unmute", else: "Mute"}
        </.button>
        <.button
          id="issues-error-delete"
          type="button"
          variant="ghost"
          size="sm"
          phx-click="request-delete"
        >
          Delete
        </.button>
      </:actions>

      <p id="issues-error-reason" class="font-mono text-sm break-words">{@error.reason}</p>

      <.panel id="issues-error-summary" title="Summary" icon="hero-exclamation-triangle">
        <.list>
          <:item title="Status">
            <div class="flex items-center gap-2">
              <.error_status_badge status={@error.status} />
              <.tag :if={@error.muted}>Muted</.tag>
            </div>
          </:item>
          <:item title="Source">
            <.tag>{source_label(@error.source)}</.tag>
          </:item>
          <:item title="Occurrences">
            <span class="font-mono tabular-nums">{@error.occurrence_count}</span>
          </:item>
          <:item title="First seen (UTC)">
            <span class="font-mono tabular-nums">{format_time(@error.first_occurrence_at)}</span>
          </:item>
          <:item title="Last seen (UTC)">
            <span class="font-mono tabular-nums">{format_time(@error.last_occurrence_at)}</span>
          </:item>
          <:item title="Function">
            <span class="font-mono">{@error.source_function}</span>
          </:item>
          <:item title="Location">
            <span class="font-mono">{@error.source_line}</span>
          </:item>
          <:item title="Fingerprint">
            <div class="flex items-center gap-2">
              <span class="font-mono text-xs text-muted break-all">{@error.fingerprint}</span>
              <.copy_button
                id="copy-fingerprint"
                value={@error.fingerprint}
                label="Copy fingerprint"
              />
            </div>
          </:item>
        </.list>
      </.panel>

      <.panel
        :if={length(@occurrences) > 1 or not is_nil(@occ_cursor)}
        id="issues-occurrence-picker"
        title={"Recent occurrences (#{length(@occurrences)} of #{@error.occurrence_count})"}
        icon="hero-clock"
      >
        <div class="flex flex-wrap items-center gap-2">
          <.button
            :for={occ <- @occurrences}
            id={"select-occ-#{occ.id}"}
            type="button"
            variant={if @selected && @selected.id == occ.id, do: "primary", else: "outline"}
            size="sm"
            phx-click="select-occurrence"
            phx-value-id={occ.id}
          >
            {format_time(occ.inserted_at)}
          </.button>
          <.button
            :if={@occ_cursor}
            id="issues-load-more-occurrences"
            type="button"
            variant="ghost"
            size="sm"
            phx-click="load-more-occurrences"
          >
            Load older
          </.button>
        </div>
      </.panel>

      <div :if={@selected} id="issues-occurrence-detail" class="space-y-4">
        <.panel id="issues-occurrence-meta" title="Occurrence" icon="hero-document-text">
          <.list>
            <:item title="Occurred (UTC)">
              <span class="font-mono tabular-nums">{format_time(@selected.inserted_at)}</span>
            </:item>
            <:item title="Reason">
              <span class="font-mono text-xs break-words">{@selected.reason}</span>
            </:item>
            <:item title="Correlation">
              <span :if={@selected.correlation_id} class="font-mono">
                <.text_link
                  id="issues-debug-log-link"
                  navigate={~p"/admin/debug-log?#{[correlation: "eq." <> @selected.correlation_id]}"}
                  title="Show debug log entries with this correlation id"
                >
                  {@selected.correlation_id}
                </.text_link>
              </span>
              <span :if={!@selected.correlation_id}>—</span>
            </:item>
            <:item title="Account">
              <.text_link
                :if={@selected.account_id}
                id="issues-account-debug-log-link"
                navigate={~p"/admin/debug-log?#{[account: "eq." <> @selected.account_id]}"}
                title="Show debug log entries for this account"
              >
                {@account_name || @selected.account_id}
              </.text_link>
              <span :if={!@selected.account_id}>—</span>
            </:item>
            <:item title="User">
              <span :if={@selected.user_id} id="issues-occurrence-user" class="font-mono text-xs">
                {@user_email || @selected.user_id}
              </span>
              <span :if={!@selected.user_id}>—</span>
            </:item>
            <:item :if={@selected.trace_id} title="Trace id">
              <span class="font-mono text-xs">{@selected.trace_id}</span>
            </:item>
          </.list>
        </.panel>

        <.panel
          :if={@stacktrace_frames != []}
          id="issues-stacktrace"
          title="Stacktrace"
          icon="hero-command-line"
        >
          <:actions>
            <.copy_button
              id="copy-stacktrace"
              value={@stacktrace_text}
              label="Copy stacktrace"
            />
          </:actions>
          <ol class="divide-y divide-base-300/60 overflow-x-auto bg-base-200 font-mono text-xs">
            <li
              :for={frame <- @stacktrace_frames}
              data-in-app={to_string(frame.in_app?)}
              class={[
                "flex items-center justify-between gap-3 border-l-2 px-3 py-1.5",
                if(frame.in_app?,
                  do: "border-primary bg-primary/10 font-semibold text-base-content",
                  else: "border-transparent text-muted"
                )
              ]}
            >
              <span class="whitespace-pre">{frame.text}</span>
              <.tag :if={frame.in_app?}>App</.tag>
            </li>
          </ol>
        </.panel>

        <.code_block id="issues-context" title="Context">
          <:source>{@context_json}</:source>
        </.code_block>

        <.panel
          :if={@selected.breadcrumbs != []}
          id="issues-breadcrumbs"
          title="Breadcrumbs"
          icon="hero-queue-list"
        >
          <ol class="space-y-1 font-mono text-xs">
            <li :for={crumb <- @selected.breadcrumbs}>{crumb}</li>
          </ol>
        </.panel>
      </div>

      <.confirm_dialog
        :if={@confirm_delete?}
        id="delete-error-dialog"
        title="Delete error"
        confirm_label="Delete error"
        destructive
        on_cancel="cancel-delete"
        on_confirm="confirm-delete"
      >
        Delete this error and all of its stored occurrences? This cannot be undone.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end
end
