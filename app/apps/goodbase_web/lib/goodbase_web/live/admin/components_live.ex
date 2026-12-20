defmodule GoodBaseWeb.Admin.ComponentsLive do
  @moduledoc """
  The component kitchen sink for superadmins: every shared component from
  `DESIGN.md` in its variants and states, on one page, to check a change to
  the design system in both themes and at every width.

  The data is sample data; nothing here reads or writes the database.
  """
  use GoodBaseWeb, :live_view

  alias Phoenix.LiveView.AsyncResult

  @zones ~w(UTC America/New_York America/Chicago America/Los_Angeles Europe/London
            Europe/Berlin Asia/Tokyo Australia/Sydney)

  @keys [
    %{
      id: "key-1",
      name: "Production worker",
      prefix: "sk_live_ab12…",
      created: "2026-11-02 09:14 UTC"
    },
    %{id: "key-2", name: "CI deploys", prefix: "sk_live_9f3c…", created: "2026-11-28 17:40 UTC"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Components",
       sheet: nil,
       zones: @zones,
       labels: ~w(bug billing docs ops security),
       form:
         to_form(
           %{
             "name" => "",
             "role" => "member",
             "digest" => "true",
             "time_zone" => "UTC",
             "labels" => ["docs"],
             "plan" => "pro",
             "scopes" => ["api:read"]
           },
           as: :demo
         ),
       submitted: nil,
       flag_on: true,
       view_mode: "list",
       page: 2,
       import_done: 420,
       events_shown: 3,
       keys: @keys,
       dialog: nil,
       kit_columns: ~w(email roles joined),
       kit_column_note: nil,
       kit_dialog: nil,
       kit_view_form: to_form(%{"name" => "", "owner" => "personal"}, as: :view),
       kit_files: [
         %{
           id: "sample-1",
           filename: "quarterly-report.pdf",
           byte_size: 482_100,
           content_type: "application/pdf",
           url: nil,
           image?: false
         }
       ],
       kit_streaming: false,
       kit_msg_rating: nil,
       kit_approval_status: "pending",
       kit_approval_summary: nil,
       kit_question_status: "pending",
       kit_question_summary: nil,
       kit_question_target: "staging",
       kit_secret_status: "pending",
       kit_secret_summary: nil
     )
     |> allow_upload(:attachment,
       accept: ~w(.png .jpg .pdf),
       max_entries: 3,
       max_file_size: 2_000_000,
       validator: &Waffle.LiveView.validate/1
     )
     |> load_members()}
  end

  # A slow load, so the skeletons stay on screen long enough to see.
  defp load_members(socket) do
    socket
    |> assign(:members, AsyncResult.loading())
    |> assign_async(:members, fn ->
      Process.sleep(3_000)
      {:ok, %{members: ["Grace Hopper", "Ada Lovelace", "Alan Turing"]}}
    end)
  end

  @kit_rows [
    %{id: "kit-row-ada", name: "Ada Lovelace", joined: ~D[2026-03-14]},
    %{id: "kit-row-alan", name: "Alan Turing", joined: ~D[2026-11-02]},
    %{id: "kit-row-grace", name: "Grace Hopper", joined: ~D[2026-07-21]}
  ]
  @kit_sorts ~w(name.asc name.desc joined.asc joined.desc)
  @kit_column_options [
    {"email", "Email"},
    {"roles", "Roles"},
    {"joined", "Joined"},
    {"confirmed", "Confirmed"}
  ]
  @kit_column_keys Enum.map(@kit_column_options, &elem(&1, 0))
  @kit_views [
    %{id: "kit-view-open", name: "Open invites", user_id: nil},
    %{id: "kit-view-admins", name: "Admins", user_id: nil},
    %{id: "kit-view-mine", name: "My recent joins", user_id: "me"}
  ]

  # The sortable table's order lives in the URL, as on a real list page.
  @impl true
  def handle_params(params, _url, socket) do
    sort = if params["sort"] in @kit_sorts, do: params["sort"], else: "name.asc"
    [field, direction] = String.split(sort, ".")
    field = String.to_existing_atom(field)
    direction = String.to_existing_atom(direction)
    sorter = if field == :joined, do: {direction, Date}, else: direction
    rows = Enum.sort_by(@kit_rows, &Map.fetch!(&1, field), sorter)

    {:noreply, assign(socket, kit_sort: sort, kit_rows: rows)}
  end

  defp kit_views, do: @kit_views
  defp kit_column_options, do: @kit_column_options

  defp kit_sort(current, field) do
    direction =
      cond do
        current == field <> ".asc" -> :asc
        current == field <> ".desc" -> :desc
        true -> nil
      end

    next = if direction == :asc, do: "desc", else: "asc"
    %{direction: direction, patch: "/admin/components?sort=#{field}.#{next}"}
  end

  @impl true
  def handle_event("open_sheet", %{"side" => side}, socket)
      when side in ~w(right left top bottom),
      do: {:noreply, assign(socket, :sheet, side)}

  def handle_event("close_sheet", _params, socket), do: {:noreply, assign(socket, :sheet, nil)}

  def handle_event("toggle_flag", _params, socket),
    do: {:noreply, update(socket, :flag_on, &(not &1))}

  def handle_event("view_mode", %{"mode" => mode}, socket) when mode in ~w(list grid),
    do: {:noreply, assign(socket, :view_mode, mode)}

  def handle_event("page", %{"to" => to}, socket) do
    page = to |> String.to_integer() |> max(1) |> min(9)
    {:noreply, assign(socket, :page, page)}
  end

  def handle_event("reload_members", _params, socket), do: {:noreply, load_members(socket)}

  def handle_event("advance_import", _params, socket),
    do: {:noreply, update(socket, :import_done, &min(&1 + 180, 1_200))}

  def handle_event("validate", %{"demo" => params}, socket),
    do: {:noreply, assign(socket, :form, to_form(params, as: :demo))}

  def handle_event("save", %{"demo" => params}, socket) do
    {:noreply,
     socket
     |> assign(:form, to_form(params, as: :demo))
     |> assign(:submitted, params)}
  end

  def handle_event("more_events", _params, socket),
    do: {:noreply, update(socket, :events_shown, &min(&1 + 3, length(events())))}

  def handle_event("cancel-upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :attachment, ref)}

  def handle_event("remove-sample-file", %{"id" => id}, socket) do
    files = Enum.reject(socket.assigns.kit_files, &(&1.id == id))
    {:noreply, assign(socket, :kit_files, files)}
  end

  def handle_event("open_dialog", %{"kind" => kind}, socket) when kind in ~w(editor confirm),
    do: {:noreply, assign(socket, :dialog, kind)}

  def handle_event("close_dialog", _params, socket), do: {:noreply, assign(socket, :dialog, nil)}

  def handle_event("flash", _params, socket),
    do: {:noreply, put_flash(socket, :info, "Key Production worker renamed.")}

  def handle_event("toggle_column", %{"column" => column}, socket)
      when column in @kit_column_keys and column != "email" do
    columns = socket.assigns.kit_columns

    columns =
      if column in columns, do: List.delete(columns, column), else: columns ++ [column]

    {:noreply, assign(socket, kit_columns: columns, kit_column_note: nil)}
  end

  def handle_event("move_column", %{"column" => column, "direction" => direction}, socket)
      when direction in ~w(up down) do
    columns = socket.assigns.kit_columns
    index = Enum.find_index(columns, &(&1 == column))
    target = if direction == "up", do: index && index - 1, else: index && index + 1

    if (index && target >= 1) and target < length(columns) do
      moved = columns |> List.delete_at(index) |> List.insert_at(target, column)
      label = @kit_column_options |> List.keyfind(column, 0) |> elem(1)
      note = "#{label} moved to position #{target + 1} of #{length(moved)}."
      {:noreply, assign(socket, kit_columns: moved, kit_column_note: note)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("open_save_as", _params, socket),
    do: {:noreply, assign(socket, :kit_dialog, :save)}

  def handle_event("delete_view", _params, socket),
    do: {:noreply, assign(socket, :kit_dialog, :delete)}

  def handle_event(event, _params, socket)
      when event in ~w(close_view_dialog save_view_as confirm_delete_view),
      do: {:noreply, assign(socket, :kit_dialog, nil)}

  def handle_event("toggle_streaming", _params, socket),
    do: {:noreply, update(socket, :kit_streaming, &(not &1))}

  def handle_event("stop_streaming", _params, socket),
    do: {:noreply, assign(socket, :kit_streaming, false)}

  def handle_event("rate_kit_msg", %{"rating" => rating}, socket)
      when rating in ~w(up down) do
    next = if socket.assigns.kit_msg_rating == rating, do: nil, else: rating
    {:noreply, assign(socket, :kit_msg_rating, next)}
  end

  def handle_event("approve_kit_tool", _params, socket) do
    {:noreply,
     assign(socket,
       kit_approval_status: "approved",
       kit_approval_summary: "Approved · 2026-12-11 14:05 UTC"
     )}
  end

  def handle_event("deny_kit_tool", _params, socket) do
    {:noreply,
     assign(socket,
       kit_approval_status: "denied",
       kit_approval_summary: "Denied · 2026-12-11 14:05 UTC"
     )}
  end

  def handle_event("change_kit_questions", %{"target" => target}, socket)
      when target in ~w(staging production) do
    {:noreply, assign(socket, :kit_question_target, target)}
  end

  def handle_event("submit_kit_questions", params, socket) do
    target = Map.get(params, "target", socket.assigns.kit_question_target)

    {:noreply,
     assign(socket,
       kit_question_status: "answered",
       kit_question_target: target,
       kit_question_summary: "Target: #{target}"
     )}
  end

  def handle_event("skip_kit_questions", _params, socket) do
    {:noreply,
     assign(socket,
       kit_question_status: "expired",
       kit_question_summary: "Skipped"
     )}
  end

  def handle_event("submit_kit_secret", _params, socket) do
    {:noreply,
     assign(socket,
       kit_secret_status: "provided",
       kit_secret_summary: "Handed to staging runner"
     )}
  end

  def handle_event("cancel_kit_secret", _params, socket) do
    {:noreply,
     assign(socket,
       kit_secret_status: "cancelled",
       kit_secret_summary: "Cancelled"
     )}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp events do
    [
      {~U[2026-12-09 16:45:00Z], "hero-no-symbol-mini", "Key Deploy revoked"},
      {~U[2026-12-09 15:30:00Z], nil, "Grace Hopper joined the account"},
      {~U[2026-12-09 14:05:00Z], "hero-key-mini", "Key Deploy created"},
      {~U[2026-12-08 11:20:00Z], nil, "Ada Lovelace changed her roles to Admin"},
      {~U[2026-12-07 09:00:00Z], "hero-envelope-mini", "Digest sent to 12 members"},
      {~U[2026-12-06 18:10:00Z], nil, "Account created"}
    ]
  end

  # Fixed values, so the page looks the same on every visit.
  defp chart_points do
    [42, 58, 51, 77, 64, 12, 9, 88, 95, 71, 66, 103, 20, 14]
    |> Enum.with_index(1)
    |> Enum.map(fn {value, day} ->
      %{label: Date.to_iso8601(Date.add(~D[2026-11-26], day)), value: value}
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Components"
      active={:components}
    >
      <p class="text-sm text-muted">
        Every shared component in its variants. Check a design-system change here in light and dark, and at 400px.
      </p>

      <.panel id="kit-buttons" title="Buttons and button groups" icon="hero-cursor-arrow-rays">
        <div class="flex flex-wrap items-center gap-3">
          <.button variant="primary">Primary</.button>
          <.button>Soft</.button>
          <.button variant="outline">Outline</.button>
          <.button variant="ghost">Ghost</.button>
          <.button variant="danger">Danger</.button>
          <.button size="sm" icon="hero-plus-mini">Small</.button>
          <.button disabled>Disabled</.button>
        </div>
        <p class="mt-4 flex flex-wrap items-center gap-2 text-sm">
          Read the <.text_link href="#kit-forms">form examples</.text_link>
          below, or copy a command:
          <.tag>mix phx.server</.tag>
          <.copy_button id="kit-copy-command" value="mix phx.server" label="Copy command" />
          <.copy_button id="kit-copy-labelled" value="sk_live_ab12" label="Copy key prefix">
            Copy
          </.copy_button>
        </p>
        <div class="mt-4 flex flex-wrap items-center gap-3">
          <.button_group id="kit-pager" label="Pages">
            <.button
              variant="outline"
              size="sm"
              aria-label="Previous page"
              phx-click="page"
              phx-value-to={@page - 1}
              disabled={@page == 1}
            >
              <.icon name="hero-chevron-left-mini" class="size-4" />
            </.button>
            <.button_group_text id="kit-pager-text">Page {@page} of 9</.button_group_text>
            <.button
              variant="outline"
              size="sm"
              aria-label="Next page"
              phx-click="page"
              phx-value-to={@page + 1}
              disabled={@page == 9}
            >
              <.icon name="hero-chevron-right-mini" class="size-4" />
            </.button>
          </.button_group>

          <.button_group id="kit-view-mode" label="View">
            <.button
              :for={mode <- ~w(list grid)}
              variant={if @view_mode == mode, do: "soft", else: "outline"}
              size="sm"
              aria-pressed={to_string(@view_mode == mode)}
              phx-click="view_mode"
              phx-value-mode={mode}
            >
              {String.capitalize(mode)}
            </.button>
          </.button_group>

          <.split_button id="kit-approve" menu_label="More ways to approve">
            Approve
            <:menu>
              <button type="button" class="menu-item" phx-click={hide_popover("kit-approve-menu")}>
                Approve with note…
              </button>
            </:menu>
          </.split_button>

          <.button_group id="kit-vertical" label="Zoom" orientation="vertical">
            <.button variant="outline" size="sm" aria-label="Zoom in">
              <.icon name="hero-plus-mini" class="size-4" />
            </.button>
            <.button variant="outline" size="sm" aria-label="Zoom out">
              <.icon name="hero-minus-mini" class="size-4" />
            </.button>
          </.button_group>
        </div>
      </.panel>

      <.panel id="kit-overlays" title="Menus, popovers, dialogs and sheets" icon="hero-square-2-stack">
        <div class="flex flex-wrap items-center gap-3">
          <.menu
            id="kit-menu"
            label="Row actions"
            position="start"
            trigger_class="ui-button ui-button-outline ui-button-sm"
            panel_class="w-56"
          >
            <:trigger>Actions <.icon name="hero-chevron-down-mini" class="size-4" /></:trigger>
            <.menu_label>Key</.menu_label>
            <li>
              <button type="button" class="menu-item">
                <.icon name="hero-pencil-square-mini" class="size-4 text-muted" /> Rename
              </button>
            </li>
            <li>
              <button type="button" class="menu-item" aria-current="true">
                <.icon name="hero-document-duplicate-mini" class="size-4 text-muted" /> Duplicate
              </button>
            </li>
            <.menu_separator />
            <li>
              <button type="button" class="menu-item">
                <.icon name="hero-trash-mini" class="size-4 text-muted" /> Revoke
              </button>
            </li>
          </.menu>

          <.popover id="kit-popover">
            <:trigger size="sm">Add note</:trigger>
            <:title>Key note</:title>
            <:description>Shown to everyone who can see this key.</:description>
            <.input name="note" id="kit-note" type="textarea" label="Note" value="" />
            <.button size="sm" variant="primary" phx-click={hide_popover("kit-popover")}>
              Save note
            </.button>
          </.popover>

          <.button
            :for={side <- ~w(right left top bottom)}
            id={"kit-open-sheet-#{side}"}
            size="sm"
            variant="outline"
            phx-click="open_sheet"
            phx-value-side={side}
          >
            Sheet {side}
          </.button>
          <.button
            id="kit-open-editor-dialog"
            size="sm"
            variant="outline"
            phx-click="open_dialog"
            phx-value-kind="editor"
          >
            Editor dialog
          </.button>
          <.button
            id="kit-open-confirm-dialog"
            size="sm"
            variant="ghost"
            phx-click="open_dialog"
            phx-value-kind="confirm"
          >
            Revoke key
          </.button>
        </div>
      </.panel>

      <.panel id="kit-status" title="Notices, progress and badges" icon="hero-signal">
        <div class="grid gap-3">
          <.notice id="kit-notice-neutral">A neutral notice stays on the page.</.notice>
          <.notice id="kit-notice-info" kind="info">Changes apply to new sessions only.</.notice>
          <.notice id="kit-notice-warning" kind="warning">
            <:title>Copy the key now</:title>
            It is not shown again.
          </.notice>
          <.notice id="kit-notice-error" kind="error">
            <:title>Sync stopped</:title>
            The provider refused our token at 14:02 UTC. Reconnect to resume.
            <:actions>
              <.button size="sm" variant="outline">Reconnect</.button>
            </:actions>
          </.notice>
        </div>

        <div class="mt-6 grid gap-4 sm:grid-cols-2">
          <.progress
            id="kit-progress-import"
            label="Importing contacts"
            value={@import_done}
            max={1_200}
          />
          <.progress id="kit-progress-upload" label="Uploading report.pdf" value={64} />
          <.progress id="kit-progress-unknown" label="Preparing export" />
          <.progress id="kit-progress-failed" label="Backup failed at 38%" value={38} kind="error" />
        </div>
        <.button
          id="kit-advance-import"
          class="mt-3"
          size="sm"
          variant="outline"
          phx-click="advance_import"
        >
          Import more
        </.button>

        <div class="mt-6 flex flex-wrap items-center gap-2">
          <.status_badge>Draft</.status_badge>
          <.status_badge kind="primary" dot>Active</.status_badge>
          <.status_badge kind="error" dot>Failed</.status_badge>
          <.tag>pk_live_ab12…</.tag>
          <span class="text-sm">Syncing <.spinner /></span>
          <span id="kit-spinner-labelled"><.spinner label="Loading entries" /></span>
          <.meter
            id="kit-meter-ok"
            label="Context window"
            value={42_000}
            max={128_000}
            valuetext="42k / 128k tokens"
            show_percent
          />
          <.meter
            id="kit-meter-warn"
            label="Hourly quota"
            value={820}
            max={1_000}
            valuetext="820 / 1,000 requests"
            show_percent
          />
          <.meter
            id="kit-meter-err"
            label="Storage"
            value={96}
            max={100}
            valuetext="96 / 100 GB"
            show_percent
          />
          <.button id="kit-flash" class="ml-auto" size="sm" variant="outline" phx-click="flash">
            Show a flash
          </.button>
        </div>
      </.panel>

      <.panel id="kit-views" title="Saved views" icon="hero-bookmark">
        <.view_bar id="kit-view-bar" name="Admins" modified savable>
          <:views>
            <.view_nav
              id="kit-view-nav"
              built_in={[
                %{id: "kit-nav-all", label: "All", patch: "/admin/components", current: false}
              ]}
              account={[
                %{
                  id: "kit-nav-open",
                  label: "Open invites",
                  patch: "/admin/components",
                  current: false
                },
                %{id: "kit-nav-admins", label: "Admins", patch: "/admin/components", current: true}
              ]}
              personal={[
                %{
                  id: "kit-nav-mine",
                  label: "My recent joins",
                  patch: "/admin/components",
                  current: false
                }
              ]}
            />
          </:views>
          <:actions>
            <.manage_views id="kit-manage-views" views={kit_views()} />
            <.column_picker
              id="kit-columns"
              options={kit_column_options()}
              columns={@kit_columns}
              required={["email"]}
              announcement={@kit_column_note}
            />
          </:actions>
        </.view_bar>
        <p class="mt-3 text-sm text-muted">
          Shown columns: <span id="kit-column-readout">{Enum.join(@kit_columns, ", ")}</span>
        </p>
        <.save_view_dialog
          :if={@kit_dialog == :save}
          id="kit-save-view"
          form={@kit_view_form}
          show_owner
        />
        <.delete_view_dialog :if={@kit_dialog == :delete} id="kit-delete-view" name="Open invites" />
      </.panel>

      <.panel id="kit-table" title="Sortable table" icon="hero-table-cells">
        <.table id="kit-sortable" rows={@kit_rows} row_id={& &1.id}>
          <:col :let={row} label="Name" sort={kit_sort(@kit_sort, "name")}>{row.name}</:col>
          <:col :let={row} label="Joined" sort={kit_sort(@kit_sort, "joined")}>
            {Calendar.strftime(row.joined, "%Y-%m-%d")}
          </:col>
          <:col :let={row} label="Initials">
            {row.name |> String.split() |> Enum.map_join(&String.first/1)}
          </:col>
        </.table>
      </.panel>

      <.panel id="kit-loading" title="Skeletons" icon="hero-arrow-path">
        <.async_result :let={members} assign={@members}>
          <:loading>
            <div id="kit-members-loading" aria-busy="true" class="grid gap-3">
              <div :for={_ <- 1..3} class="flex items-center gap-3">
                <.skeleton shape="avatar" class="size-7" />
                <div class="grid flex-1 gap-2">
                  <.skeleton class="w-40" />
                  <.skeleton class="w-24" />
                </div>
              </div>
            </div>
          </:loading>
          <ul id="kit-members" class="grid gap-3">
            <li :for={name <- members} class="flex items-center gap-3 text-sm">
              <.avatar name={name} />
              {name}
            </li>
          </ul>
        </.async_result>
        <.button
          id="kit-reload-members"
          class="mt-4"
          size="sm"
          variant="outline"
          phx-click="reload_members"
        >
          Load again
        </.button>
        <div class="mt-4 grid gap-2">
          <p class="text-xs text-muted">Always loading, for comparison:</p>
          <.skeleton shape="block" class="h-16 w-full" />
        </div>
      </.panel>

      <.panel
        id="kit-forms"
        title="Switches, choices and comboboxes"
        icon="hero-adjustments-horizontal"
      >
        <div class="mb-6 flex items-center gap-3 text-sm">
          <span>Feature flag in a row:</span>
          <.switch
            id="kit-flag-switch"
            checked={@flag_on}
            label="new_checkout on"
            phx-click="toggle_flag"
          />
        </div>

        <.form for={@form} id="kit-form" phx-change="validate" phx-submit="save">
          <div class="grid gap-x-4 sm:grid-cols-2">
            <.input
              field={@form[:name]}
              label="Key name"
              placeholder="Production worker"
              hint="Shown in the key list."
            />
            <.input
              field={@form[:role]}
              type="select"
              label="Role"
              options={[{"Owner", "owner"}, {"Admin", "admin"}, {"Member", "member"}]}
            />
            <.input
              name="kit-invalid"
              id="kit-invalid"
              label="Webhook URL"
              value="htp://example"
              errors={["must start with https://"]}
            />
            <.input
              name="kit-readonly"
              id="kit-readonly"
              label="Key prefix"
              value="sk_live_ab12"
              readonly
            />
          </div>
          <.input field={@form[:notes]} type="textarea" label="Notes" />
          <.choice_group
            id="kit-scopes"
            legend="Scopes"
            name="demo[scopes][]"
            allow_empty
            selected={@form[:scopes].value}
            options={[
              %{
                id: "kit-scope-read",
                value: "api:read",
                label: "Read",
                description: "List and fetch records."
              },
              %{
                id: "kit-scope-write",
                value: "api:write",
                label: "Write",
                description: "Create and change records."
              },
              %{
                id: "kit-scope-admin",
                value: "api:admin",
                label: "Admin",
                description: "Only owners can grant this.",
                disabled: true
              }
            ]}
          />
          <.input
            field={@form[:agree]}
            type="checkbox"
            label="Email me when the key is used from a new IP"
          />
          <.switch field={@form[:digest]} label="Weekly digest">
            <:description>A summary of the week's activity, sent on Mondays.</:description>
          </.switch>
          <div class="grid gap-x-4 sm:grid-cols-2">
            <.combobox
              field={@form[:time_zone]}
              label="Time zone"
              options={@zones}
              clearable
              placeholder="Search time zones"
            />
            <.combobox
              field={@form[:labels]}
              label="Labels"
              options={@labels}
              multiple
              placeholder="Add a label"
              hint="Choose any number."
            />
          </div>
          <.choice_group
            id="kit-plan"
            type="radio"
            legend="Plan"
            name={@form[:plan].name}
            selected={@form[:plan].value}
            options={[
              %{
                id: "kit-plan-free",
                value: "free",
                label: "Free",
                description: "One member, no API."
              },
              %{id: "kit-plan-pro", value: "pro", label: "Pro", description: "Up to 25 members."},
              %{id: "kit-plan-legacy", value: "legacy", label: "Legacy", disabled: true}
            ]}
          />
          <.form_actions>
            <.button id="kit-form-save" variant="primary">Save</.button>
          </.form_actions>
        </.form>
        <.code_block :if={@submitted} id="kit-form-submitted" title="Submitted">
          <:source>{inspect(@submitted, pretty: true)}</:source>
        </.code_block>
      </.panel>

      <.panel id="kit-uploads" title="Uploads" icon="hero-arrow-up-tray">
        <form id="kit-upload-form" phx-change="upload_changed">
          <.upload
            upload={@uploads.attachment}
            label="Attachments"
            hint="Pick an image for preview, or a large/.txt file to see validation errors."
            preview
            files={@kit_files}
            on_remove="remove-sample-file"
          />
        </form>
      </.panel>

      <.panel id="kit-page" title="Tabs, steps and runs" icon="hero-queue-list">
        <.tabs id="kit-tabs" label="Example format">
          <:tab id="steps" label="Steps">
            <.steps>
              <:step title="Create an API key" state="done">A key authenticates requests.</:step>
              <:step title="Check that the key works" state="current">
                This returns the user and account the key belongs to.
                <.code_block
                  id="kit-code-curl"
                  language="bash"
                  copy={~s(curl -H "Authorization: Bearer $API_KEY" /api/v1/me)}
                >
                  <:line>curl -H "Authorization: Bearer $API_KEY" /api/v1/me</:line>
                </.code_block>
              </:step>
              <:step title="Browse the endpoints">The API reference lists every endpoint.</:step>
            </.steps>
          </:tab>
          <:tab id="text" label="Text">
            <p class="text-sm">A second panel, so the arrow keys have somewhere to go.</p>
          </:tab>
        </.tabs>

        <div class="mt-6 grid gap-4 lg:grid-cols-2">
          <.steps id="kit-agent-plan" title="Agent plan" collapsible compact>
            <:step title="Inspect jwt.verify call" state="done" />
            <:step title="Pin HS256 allowlist" state="running" />
            <:step title="Check legacy token test" state="error">
              Rejected unsigned fixture token.
            </:step>
            <:step title="Run mix precommit" />
          </.steps>

          <.run_list id="kit-runs" title="Agent runs" summary="1 active">
            <:run
              id="kit-run-1"
              label="Search auth middleware"
              status="running"
              detail="Reading jwt.ex"
              elapsed="4.2s"
            />
            <:run
              id="kit-run-2"
              label="Run auth tests"
              status="done"
              detail="14 passed"
              elapsed="1.8s"
            >
              <.code_block id="kit-run-2-cmd" language="bash" copy="mix test test/auth_test.exs">
                <:line>mix test test/auth_test.exs</:line>
              </.code_block>
            </:run>
            <:run
              id="kit-run-3"
              label="Lint migration"
              status="error"
              detail="exit 1"
              elapsed="0.9s"
            />
            <:run id="kit-run-4" label="Open pull request" status="pending" />
          </.run_list>
        </div>
      </.panel>

      <.panel id="kit-data" title="Stats and timeline" icon="hero-chart-bar">
        <.stats>
          <:stat label="Members">12</:stat>
          <:stat label="Requests today" description="+8% on yesterday">4,210</:stat>
          <:stat label="Errors">3</:stat>
        </.stats>
        <div id="kit-timeline" class="mt-6">
          <.timeline>
            <:item
              :for={{at, icon, text} <- Enum.take(events(), @events_shown)}
              at={at}
              icon={icon}
            >
              {text}
            </:item>
          </.timeline>
        </div>
        <div :if={@events_shown < length(events())} class="mt-4">
          <.load_more id="kit-load-more" phx-click="more_events" />
        </div>
      </.panel>

      <.panel id="kit-charts" title="Charts" icon="hero-presentation-chart-bar">
        <div class="grid gap-6 lg:grid-cols-2">
          <.bar_chart id="kit-bar-chart" label="Requests per day" points={chart_points()} />
          <.bar_list
            id="kit-bar-list"
            label="Endpoint"
            value_label="Requests"
            rows={[
              %{label: "/api/v1/accounts", value: 12_480},
              %{label: "/api/v1/users/me", value: 7_210},
              %{label: "/api/v1/service-accounts", value: 1_934},
              %{label: "/api/v1/accounts/acme-corp/members/a-much-longer-path", value: 412}
            ]}
          />
          <.bar_chart
            id="kit-bar-chart-empty"
            label="Errors per day"
            points={Enum.map(chart_points(), &%{&1 | value: 0})}
          />
          <.bar_list id="kit-bar-list-empty" label="Error" value_label="Count" rows={[]} />
        </div>
      </.panel>

      <.panel id="kit-tables" title="Tables, lists and empty states" icon="hero-table-cells">
        <.table id="kit-keys" rows={@keys} row_id={&"kit-key-#{&1.id}"}>
          <:col :let={key} label="Name">
            <span class="flex items-center gap-2">
              <.avatar name={key.name} size="sm" />{key.name}
            </span>
          </:col>
          <:col :let={key} label="Prefix">
            <.tag>{key.prefix}</.tag>
          </:col>
          <:col :let={key} label="Created (UTC)">
            <span class="whitespace-nowrap font-mono text-xs tabular-nums">{key.created}</span>
          </:col>
          <:action :let={key}>
            <.button
              type="button"
              variant="ghost"
              size="sm"
              icon="hero-trash-mini"
              aria-label={"Revoke #{key.name}"}
              phx-click="open_dialog"
              phx-value-kind="confirm"
            >
              Revoke
            </.button>
          </:action>
        </.table>
        <div class="mt-6 grid gap-6 md:grid-cols-2">
          <.list>
            <:item title="Account">Acme Corp</:item>
            <:item title="Owner">grace@example.com</:item>
            <:item title="Created">
              <span class="font-mono text-xs">2026-11-02 09:14 UTC</span>
            </:item>
          </.list>
          <.empty_state id="kit-empty" icon="hero-key" title="No API keys yet">
            Create a key to call the API from scripts and services.
            <:actions><.button variant="primary" size="sm">Create key</.button></:actions>
          </.empty_state>
        </div>
      </.panel>

      <.panel id="kit-page-header" title="Breadcrumbs and page header" icon="hero-window">
        <.breadcrumbs items={[
          %{label: "Acme Corp", to: ~p"/admin/components"},
          %{label: "API keys", to: ~p"/admin/components"},
          %{label: "Production worker"}
        ]} />
        <div class="mt-4">
          <.header icon="hero-key">
            API keys
            <:subtitle>Keys authenticate API requests as you, in <code>acme-corp</code>.</:subtitle>
            <:actions><.button variant="primary" size="sm">Create key</.button></:actions>
          </.header>
        </div>
      </.panel>

      <.panel id="kit-accordion-panel" title="Accordion" icon="hero-bars-3-bottom-left">
        <.accordion id="kit-accordion" exclusive>
          <:item title="Who can see an API key?" open>
            Nobody. It is shown once, when it is created.
          </:item>
          <:item title="Can I rotate a key?">
            Create a new key, move your scripts to it, then revoke the old one.
          </:item>
          <:item title="What happens when a key is revoked?">
            Requests made with it fail with 401 at once, on every node.
          </:item>
        </.accordion>
      </.panel>

      <.panel id="kit-conversation" title="Conversation" icon="hero-chat-bubble-left-right">
        <div class="grid gap-4">
          <.message avatar="Grace Hopper">
            <:header>Grace Hopper <time>2026-12-09 14:02 UTC</time></:header>
            <.bubble>The build failed while installing dependencies.</.bubble>
          </.message>
          <.message align="end">
            <:header>You <time>14:03</time></:header>
            <.bubble variant="primary">Can you share the exact error?</.bubble>
            <:footer>Read</:footer>
          </.message>
          <.message_group>
            <.message avatar="">
              <.bubble>Here it is:</.bubble>
            </.message>
            <.message avatar="Grace Hopper">
              <.bubble variant="outline">
                <code class="font-mono text-xs">** (Mix) Could not start application goodbase</code>
              </.bubble>
              <:footer>
                <.button variant="ghost" size="sm" aria-label="Copy Grace Hopper's error">
                  <.icon name="hero-clipboard-mini" class="size-4" />
                </.button>
              </:footer>
            </.message>
          </.message_group>
          <.message align="end">
            <.bubble_group>
              <.bubble variant="primary" align="end">Thanks.</.bubble>
              <.bubble variant="error" align="end">
                Not sent: you are offline.
                <:reactions aria-label="Reactions: thumbs up">👍</:reactions>
              </.bubble>
            </.bubble_group>
          </.message>
          <.message>
            <:header>Assistant <time>2026-12-11 14:04 UTC</time></:header>
            <.reasoning_block id="kit-reasoning-inline" state="thinking" />
            <.reasoning_block id="kit-reasoning-done" duration="5s">
              Located <code>jwt.verify</code> inside the auth middleware. No algorithms allowlist is
              set, so tokens signed with weak ciphers could be accepted.
            </.reasoning_block>
            <.bubble variant="ghost" prose streaming={@kit_streaming}>
              <p>
                Pin <code>algorithms: ["HS256"]</code>
                before verifying the token
                <.citation
                  id="kit-cite-1"
                  index={1}
                  label="Source 1: auth_plug.ex"
                  href="#kit-conversation"
                >
                  <:preview title="middleware/auth_plug.ex">
                    JWT.verify/2 accepts any header algorithm unless an allowlist is passed.
                  </:preview>
                </.citation>
                and validate both <code>iss</code>
                and <code>aud</code>
                claims <.citation index={2} label="Source 2: RFC 8725" href="#kit-conversation" />.
              </p>
            </.bubble>
            <.citation_list>
              <:source
                index={1}
                title="middleware/auth_plug.ex"
                meta="L42–58"
                href="#kit-conversation"
              />
              <:source index={2} title="RFC 8725 §3.1" />
            </.citation_list>
            <:footer>
              <.message_actions
                id="kit-msg-actions"
                copy_value={~s(Pin algorithms: ["HS256"] before verifying the token.)}
              >
                <:action
                  id="kit-rate-up"
                  icon="hero-hand-thumb-up-mini"
                  label="Mark response helpful"
                  pressed={@kit_msg_rating == "up"}
                  phx-click="rate_kit_msg"
                  values={%{rating: "up"}}
                />
                <:action
                  id="kit-rate-down"
                  icon="hero-hand-thumb-down-mini"
                  label="Mark response unhelpful"
                  pressed={@kit_msg_rating == "down"}
                  phx-click="rate_kit_msg"
                  values={%{rating: "down"}}
                />
              </.message_actions>
            </:footer>
          </.message>

          <div class="grid gap-4 lg:grid-cols-2">
            <.approval_card
              id="kit-approval-tool"
              title="Run database migration on staging"
              status={@kit_approval_status}
              resolved_summary={@kit_approval_summary}
              on_approve="approve_kit_tool"
              on_deny="deny_kit_tool"
            >
              <.code_block id="kit-approval-cmd" language="bash" copy="mix ecto.migrate">
                <:line>mix ecto.migrate</:line>
              </.code_block>
            </.approval_card>

            <.approval_card
              id="kit-approval-questions"
              title="Confirm rollout target"
              icon="hero-question-mark-circle-mini"
              status={@kit_question_status}
              resolved_summary={@kit_question_summary}
              on_submit="submit_kit_questions"
              on_change="change_kit_questions"
              on_cancel="skip_kit_questions"
            >
              <:question
                legend="Rollout target"
                name="target"
                type="radio"
                selected={@kit_question_target}
                options={[
                  %{
                    id: "kit-q-staging",
                    value: "staging",
                    label: "Staging only",
                    description: "Dry run before production"
                  },
                  %{id: "kit-q-prod", value: "production", label: "Staging then production"}
                ]}
              />
            </.approval_card>
          </div>

          <.secret_card
            id="kit-secret-card"
            title="Stripe webhook signing secret"
            status={@kit_secret_status}
            resolved_summary={@kit_secret_summary}
            on_submit="submit_kit_secret"
            on_cancel="cancel_kit_secret"
            placeholder="whsec_…"
          >
            Sent directly to the staging runner and never written to the thread.
          </.secret_card>

          <div class="flex flex-wrap items-center gap-3">
            <form onsubmit="return false" class="w-full max-w-md">
              <.composer
                id="kit-composer"
                name="kit_composer[body]"
                streaming={@kit_streaming}
                on_stop="stop_streaming"
                hint={if(@kit_streaming, do: "Generating response…", else: "Enter to send")}
              >
                <:tools>
                  <.meter
                    id="kit-composer-meter"
                    label="Context window"
                    value={81_900}
                    max={128_000}
                    valuetext="81.9k / 128k tokens"
                    show_percent
                  />
                </:tools>
              </.composer>
            </form>
            <.button
              id="kit-toggle-streaming"
              type="button"
              variant="outline"
              size="sm"
              phx-click="toggle_streaming"
            >
              {if @kit_streaming, do: "Finish streaming", else: "Simulate streaming"}
            </.button>
          </div>
        </div>
      </.panel>

      <.sheet
        :if={@sheet}
        id="kit-sheet"
        title="Edit member"
        side={@sheet}
        on_cancel="close_sheet"
      >
        <:description>Changes apply when you save.</:description>
        <.input name="name" id="kit-sheet-name" label="Name" value="Grace Hopper" />
        <.input name="email" id="kit-sheet-email" label="Email" value="grace@example.com" />
        <:footer>
          <.button type="button" variant="ghost" phx-click="close_sheet">Cancel</.button>
          <.button type="button" variant="primary" phx-click="close_sheet">Save member</.button>
        </:footer>
      </.sheet>
      <.editor_dialog
        :if={@dialog == "editor"}
        id="kit-editor-dialog"
        title="Rename key"
        on_cancel="close_dialog"
      >
        <.input name="key_name" id="kit-dialog-name" label="Name" value="Production worker" />
        <.dialog_actions>
          <.button type="button" variant="ghost" phx-click="close_dialog">Cancel</.button>
          <.button type="button" variant="primary" phx-click="close_dialog">Rename key</.button>
        </.dialog_actions>
      </.editor_dialog>

      <.confirm_dialog
        :if={@dialog == "confirm"}
        id="kit-confirm-dialog"
        title="Revoke API key"
        confirm_label="Revoke key"
        on_confirm="close_dialog"
        on_cancel="close_dialog"
      >
        Anything using <strong>Production worker</strong> loses access immediately.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end
end
