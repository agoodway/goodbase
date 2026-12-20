defmodule GoodBaseWeb.Components.Views do
  @moduledoc """
  The saved views pattern: the controls of a list page whose filters,
  columns and order can be saved as named views (`GoodBase.Views`).

    * `view_nav/1` - the page's views in three groups (built-in, the
      account's, the viewer's own), as a menu or a sidebar list
    * `view_bar/1` - the current view, a "Modified" badge, and Save, Save as
      new view and Reset
    * `save_view_dialog/1` - names a view and, for holders of
      `views:manage`, chooses "Just me" or "Everyone"
    * `manage_views/1` - rename, move up and down, and delete each view the
      viewer may change
    * `delete_view_dialog/1` - the confirmation before deleting a view
      shared with the account
    * `column_picker/1` - which columns show, and in what order

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. None of them names a page type or renders a
  filter value: a page maps its views and columns to them and handles the
  events they push.

  Move buttons that can't move (the first of a group up, the last down)
  stay focusable and read as unavailable (`aria-disabled`), sending
  nothing, so focus stays on a button that just moved its row to an end.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  import GoodBaseWeb.CoreComponents
  import GoodBaseWeb.Components.{Actions, Dialogs, Forms, Status}

  @doc """
  The page's views: `built_in` (under \"Views\"), `account` (under
  \"Everyone\") and `personal` (under \"Just me\"). Each view is a map with
  `id` (its DOM id), `label`, `patch` and `current`; an empty group is left
  out, and the current view carries `aria-current`.

  `layout=\"menu\"` (the default) is a `menu/1` whose trigger names the
  current view, for a page without a second sidebar. `layout=\"list\"` is a
  plain navigation list, for a sidebar.
  """
  attr :id, :string, required: true
  attr :built_in, :list, required: true
  attr :account, :list, default: []
  attr :personal, :list, default: []
  attr :layout, :string, default: "menu", values: ~w(menu list)

  def view_nav(assigns) do
    assigns =
      assign(assigns,
        groups:
          Enum.reject(
            [
              {"built-in", "Views", assigns.built_in},
              {"account", "Everyone", assigns.account},
              {"personal", "Just me", assigns.personal}
            ],
            fn {_key, _label, views} -> views == [] end
          ),
        current: Enum.find(assigns.built_in ++ assigns.account ++ assigns.personal, & &1.current)
      )

    ~H"""
    <.menu
      :if={@layout == "menu"}
      id={@id}
      label={if @current, do: "Views, current: #{@current.label}", else: "Views"}
      position="start"
      panel_class="w-64"
    >
      <:trigger>
        <span class="ui-view-current">{@current && @current.label}</span>
        <.icon name="hero-chevron-down-mini" class="size-4" />
      </:trigger>
      <%= for {{key, label, views}, index} <- Enum.with_index(@groups) do %>
        <.menu_separator :if={index > 0} />
        <.menu_label>{label}</.menu_label>
        <li :for={view <- views} id={"#{@id}-#{key}-#{view.id}"}>
          <.link
            id={view.id}
            patch={view.patch}
            class="menu-item"
            aria-current={view.current && "true"}
          >
            <span class="min-w-0 flex-1 break-words">{view.label}</span>
            <.icon :if={view.current} name="hero-check-mini" class="size-4" />
          </.link>
        </li>
      <% end %>
    </.menu>
    <nav :if={@layout == "list"} id={@id} aria-label="Views" class="ui-view-nav">
      <div :for={{key, label, views} <- @groups} id={"#{@id}-#{key}"}>
        <p class="ui-menu-label">{label}</p>
        <ul>
          <li :for={view <- views}>
            <.link
              id={view.id}
              patch={view.patch}
              class="menu-item"
              aria-current={view.current && "page"}
            >
              <span class="min-w-0 flex-1 break-words">{view.label}</span>
            </.link>
          </li>
        </ul>
      </div>
    </nav>
    """
  end

  @doc """
  Shows the current view and what can be done with it. `:views` holds the
  view switcher, usually `view_nav/1` as a menu; without it the bar shows
  `name` as a heading.
  Once the view is `modified`, a \"Modified\" badge shows with Save (only
  when `savable`: the viewer's own personal view, or an account view with
  `views:manage`), Save as new view and Reset. `:actions` adds controls at
  the end, such as `manage_views/1` and `column_picker/1`.

  Button ids are `<id>-save`, `<id>-save-as` and `<id>-reset`.
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :modified, :boolean, default: false
  attr :savable, :boolean, default: false
  attr :on_save, :any, default: "save_view"
  attr :on_save_as, :any, default: "open_save_as"
  attr :on_reset, :any, default: "reset_view"
  slot :views
  slot :actions

  def view_bar(assigns) do
    ~H"""
    <div id={@id} class="ui-view-bar">
      <div class="flex min-w-0 items-center gap-2">
        {render_slot(@views)}
        <h2 :if={@views == []} id={"#{@id}-name"} class="ui-view-name">{@name}</h2>
        <.status_badge :if={@modified} id={"#{@id}-modified"}>Modified</.status_badge>
      </div>
      <div class="ms-auto flex flex-wrap items-center gap-2">
        <%!-- A stable wrapper, so buttons appearing don't close an open popover beside them. --%>
        <div id={"#{@id}-changes"} class="contents">
          <.button
            :if={@modified and @savable}
            id={"#{@id}-save"}
            type="button"
            variant="primary"
            size="sm"
            phx-click={@on_save}
          >
            Save
          </.button>
          <.button
            :if={@modified}
            id={"#{@id}-save-as"}
            type="button"
            size="sm"
            phx-click={@on_save_as}
          >
            Save as new view
          </.button>
          <.button
            :if={@modified}
            id={"#{@id}-reset"}
            type="button"
            variant="ghost"
            size="sm"
            phx-click={@on_reset}
          >
            Reset
          </.button>
        </div>
        {render_slot(@actions)}
      </div>
    </div>
    """
  end

  @doc """
  Names a view to save, in an `editor_dialog/1`. `form` holds
  `name` and, when `show_owner`, `owner` (`personal` or `account`), shown as
  \"Just me\" or \"Everyone\" with a note that everyone in the account sees
  a shared view. The form's id is `<id>-form`.
  """
  attr :id, :string, required: true
  attr :form, Phoenix.HTML.Form, required: true
  attr :title, :string, default: "Save view"
  attr :submit_label, :string, default: "Save view"
  attr :show_owner, :boolean, default: false
  attr :on_submit, :string, default: "save_view_as"
  attr :on_cancel, :any, default: "close_view_dialog"

  def save_view_dialog(assigns) do
    ~H"""
    <.editor_dialog id={@id} title={@title} on_cancel={@on_cancel} size="sm">
      <.form for={@form} id={"#{@id}-form"} phx-submit={@on_submit} class="grid gap-4">
        <.input
          field={@form[:name]}
          id={"#{@id}-name"}
          label="Name"
          autocomplete="off"
          maxlength="80"
        />
        <.choice_group
          :if={@show_owner}
          id={"#{@id}-owner"}
          type="radio"
          legend="Who sees it"
          name={@form[:owner].name}
          selected={to_string(@form[:owner].value || "personal")}
          hint="Everyone in the account sees a view saved for everyone."
          options={[
            %{id: "#{@id}-owner-personal", value: "personal", label: "Just me"},
            %{id: "#{@id}-owner-account", value: "account", label: "Everyone"}
          ]}
        />
        <.dialog_actions>
          <.button id={"#{@id}-cancel"} type="button" variant="ghost" phx-click={@on_cancel}>
            Cancel
          </.button>
          <.button id={"#{@id}-submit"} type="submit" variant="primary">{@submit_label}</.button>
        </.dialog_actions>
      </.form>
    </.editor_dialog>
    """
  end

  @doc """
  The confirmation before deleting a view shared with the account
  (`confirm_dialog/1`): it names the view and says every member loses it.
  A personal view deletes without asking. The confirm button is
  `<id>-confirm`.
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :on_confirm, :any, default: "confirm_delete_view"
  attr :on_cancel, :any, default: "close_view_dialog"

  def delete_view_dialog(assigns) do
    ~H"""
    <.confirm_dialog
      id={@id}
      title="Delete view"
      confirm_label="Delete view"
      on_confirm={@on_confirm}
      on_cancel={@on_cancel}
    >
      <p class="break-words">
        Delete “{@name}” for everyone in the account? Every member loses it, and this can't be undone.
      </p>
    </.confirm_dialog>
    """
  end

  @doc """
  Lists `views` in a \"Manage views\" popover: each (a map with `id`, `name` and
  `user_id`, nil for a view shared with the account, marked \"Everyone\")
  with move up, move down, rename and delete buttons named for the view.
  Moves stay within the view's group. Each button pushes its event with
  the view's `id` (moves also `phx-value-direction`, `up` or `down`).
  Rename and delete close the popover first, so a dialog they open is not
  covered by it. The page re-renders `views` in their new order and sets
  `announcement` (\"Open orders moved to position 2 of 4.\"), read out
  politely.

  Button ids are `<id>-up-<view id>`, `<id>-down-…`, `<id>-rename-…` and
  `<id>-delete-…`; the trigger is `<id>-trigger`.
  """
  attr :id, :string, required: true
  attr :views, :list, required: true
  attr :announcement, :string, default: nil
  attr :on_move, :string, default: "move_view"
  attr :on_rename, :string, default: "rename_view"
  attr :on_delete, :string, default: "delete_view"

  def manage_views(assigns) do
    groups = assigns.views |> Enum.group_by(&is_nil(&1.user_id)) |> Map.values()
    firsts = MapSet.new(groups, &hd(&1).id)
    lasts = MapSet.new(groups, &List.last(&1).id)

    assigns =
      assign(assigns,
        rows: for(view <- assigns.views, do: {view, view.id in firsts, view.id in lasts})
      )

    ~H"""
    <.popover id={@id} align="end" class="w-96">
      <:trigger size="sm" icon="hero-adjustments-horizontal-mini">Manage views</:trigger>
      <:title>Manage views</:title>
      <p :if={@views == []} id={"#{@id}-empty"} class="text-sm text-muted">
        You have no views to manage yet.
      </p>
      <ul :if={@views != []} id={"#{@id}-list"} class="grid gap-1">
        <li :for={{view, first?, last?} <- @rows} id={"#{@id}-row-#{view.id}"} class="ui-view-row">
          <span class="min-w-0 flex-1 break-words text-sm" title={view.name}>
            {view.name}
            <span :if={is_nil(view.user_id)} class="text-muted">· Everyone</span>
          </span>
          <.move_button
            id={"#{@id}-up-#{view.id}"}
            event={@on_move}
            direction="up"
            values={%{"phx-value-id" => view.id}}
            label={"Move #{view.name} up"}
            refused={first?}
          />
          <.move_button
            id={"#{@id}-down-#{view.id}"}
            event={@on_move}
            direction="down"
            values={%{"phx-value-id" => view.id}}
            label={"Move #{view.name} down"}
            refused={last?}
          />
          <.button
            id={"#{@id}-rename-#{view.id}"}
            type="button"
            variant="ghost"
            size="sm"
            phx-click={@id |> hide_popover() |> JS.push(@on_rename, value: %{id: view.id})}
            aria-label={"Rename #{view.name}"}
          >
            <.icon name="hero-pencil-square-mini" class="size-4" />
          </.button>
          <.button
            id={"#{@id}-delete-#{view.id}"}
            type="button"
            variant="ghost"
            size="sm"
            phx-click={@id |> hide_popover() |> JS.push(@on_delete, value: %{id: view.id})}
            aria-label={"Delete #{view.name}"}
          >
            <.icon name="hero-trash-mini" class="size-4" />
          </.button>
        </li>
      </ul>
      <p id={"#{@id}-announcement"} class="sr-only" aria-live="polite">{@announcement}</p>
    </.popover>
    """
  end

  @doc """
  The \"Columns\" popover: the shown columns in order, each a checkbox with
  move up and move down, then the catalog's other columns. `required`
  columns are always shown and locked in place (their checkbox disabled, no
  moves, and nothing moves above them). Toggling pushes `on_toggle` and
  moving `on_move`, with `phx-value-column` (and `phx-value-direction`).
  `announcement` (\"Joined moved to position 3 of 4.\") is read out
  politely.

  Ids are `<id>-toggle-<column>`, `<id>-up-<column>` and `<id>-down-…`.
  """
  attr :id, :string, required: true
  attr :options, :list, required: true, doc: "the catalog as `{key, label}`"
  attr :columns, :list, required: true, doc: "the shown keys, in order"
  attr :required, :list, default: []
  attr :announcement, :string, default: nil
  attr :on_toggle, :string, default: "toggle_column"
  attr :on_move, :string, default: "move_column"

  def column_picker(assigns) do
    labels = Map.new(assigns.options)

    assigns =
      assign(assigns,
        shown: Enum.map(assigns.columns, &{&1, Map.get(labels, &1, &1)}),
        others: Enum.reject(assigns.options, fn {key, _label} -> key in assigns.columns end),
        locked: length(Enum.take_while(assigns.columns, &(&1 in assigns.required))),
        last: length(assigns.columns) - 1
      )

    ~H"""
    <.popover id={@id} align="end" class="w-72">
      <:trigger size="sm" icon="hero-view-columns-mini">Columns</:trigger>
      <:title>Columns</:title>
      <ol id={"#{@id}-shown"} class="grid gap-0.5" aria-label="Shown columns">
        <li
          :for={{{key, label}, index} <- Enum.with_index(@shown)}
          id={"#{@id}-column-#{key}"}
          class="ui-view-row"
        >
          <label class="flex min-w-0 flex-1 items-center gap-2 text-sm">
            <input
              type="checkbox"
              id={"#{@id}-toggle-#{key}"}
              class="ui-checkbox"
              checked
              disabled={key in @required}
              phx-click={key not in @required && @on_toggle}
              phx-value-column={key}
            />
            <span class="min-w-0 truncate">{label}</span>
            <span :if={key in @required} class="text-muted">Always shown</span>
          </label>
          <%= if key not in @required do %>
            <.move_button
              id={"#{@id}-up-#{key}"}
              event={@on_move}
              direction="up"
              values={%{"phx-value-column" => key}}
              label={"Move #{label} up"}
              refused={index <= @locked}
            />
            <.move_button
              id={"#{@id}-down-#{key}"}
              event={@on_move}
              direction="down"
              values={%{"phx-value-column" => key}}
              label={"Move #{label} down"}
              refused={index >= @last}
            />
          <% end %>
        </li>
      </ol>
      <ul :if={@others != []} id={"#{@id}-others"} class="ui-view-others" aria-label="Other columns">
        <li :for={{key, label} <- @others} id={"#{@id}-column-#{key}"} class="ui-view-row">
          <label class="flex min-w-0 flex-1 items-center gap-2 text-sm">
            <input
              type="checkbox"
              id={"#{@id}-toggle-#{key}"}
              class="ui-checkbox"
              phx-click={@on_toggle}
              phx-value-column={key}
            />
            <span class="min-w-0 truncate">{label}</span>
          </label>
        </li>
      </ul>
      <p id={"#{@id}-announcement"} class="sr-only" aria-live="polite">{@announcement}</p>
    </.popover>
    """
  end

  attr :id, :string, required: true
  attr :event, :string, required: true
  attr :direction, :string, required: true, values: ~w(up down)
  attr :values, :map, required: true, doc: "its `phx-value-*` attributes"
  attr :label, :string, required: true
  attr :refused, :boolean, default: false

  defp move_button(assigns) do
    ~H"""
    <.button
      id={@id}
      type="button"
      variant="ghost"
      size="sm"
      aria-disabled={@refused && "true"}
      phx-click={!@refused && @event}
      phx-value-direction={@direction}
      aria-label={@label}
      {@values}
    >
      <.icon name={"hero-chevron-#{@direction}-mini"} class="size-4" />
    </.button>
    """
  end
end
