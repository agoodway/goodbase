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
           %{"digest" => "true", "time_zone" => "UTC", "labels" => ["docs"], "plan" => "pro"},
           as: :demo
         ),
       submitted: nil,
       flag_on: true,
       view_mode: "list",
       page: 2,
       import_done: 420,
       events_shown: 3
     )
     |> allow_upload(:attachment,
       accept: ~w(.png .jpg .pdf),
       max_entries: 3,
       max_file_size: 2_000_000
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

      <.panel id="kit-overlays" title="Menus, popovers and sheets" icon="hero-square-2-stack">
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
        </div>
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
            hint="Pick a large or .txt file to see the errors."
          />
        </form>
      </.panel>

      <.panel id="kit-page" title="Tabs and steps" icon="hero-queue-list">
        <.tabs id="kit-tabs" label="Example format">
          <:tab id="steps" label="Steps">
            <.steps>
              <:step title="Create an API key" state="done">A key authenticates requests.</:step>
              <:step title="Check that the key works" state="current">
                This returns the user and account the key belongs to.
                <.code_block>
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

      <.panel id="kit-accordion-panel" title="Accordion" icon="hero-bars-3-bottom-left">
        <.accordion id="kit-accordion" exclusive>
          <:item title="Who can see an API key?" open>
            Only the member who created it, and admins with Manage API keys.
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
            <.bubble variant="ghost">
              A ghost bubble has no frame and takes the whole row, for an assistant's
              longer answer or rich content such as lists and code.
            </.bubble>
          </.message>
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
    </Layouts.admin>
    """
  end
end
