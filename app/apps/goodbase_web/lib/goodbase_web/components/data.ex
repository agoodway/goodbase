defmodule GoodBaseWeb.Components.Data do
  @moduledoc """
  The data pattern: showing records. Tables, label/value lists, avatars,
  numbered steps, stat tiles, timelines, code and config samples, the empty
  state shown when there is nothing to list, and the button that loads the
  next page.

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. Components here take generic attributes and
  slots and know nothing about any feature; a page maps its records to them.
  """
  use Phoenix.Component
  use Gettext, backend: GoodBaseWeb.Gettext

  import GoodBaseWeb.CoreComponents
  import GoodBaseWeb.Components.Actions

  alias Phoenix.LiveView.JS

  @doc """
  Renders a data table. Below `md` each row stacks into a card whose
  values are labelled by their column.

  Pass `empty` with an `:empty_state` slot to show an empty state in place
  of the table. It renders outside the stream container.

  Pass `span_from` (a function of the row returning a column index or nil)
  with a `:span` slot to replace a row's columns from that index on with
  one cell that spans them, such as a note for a row with nothing to
  show there. Below `md` the cell shows without a label.

  Give a column `sort` to make its header a link that patches to another
  order: `%{direction: :asc | :desc | nil, patch: path}`. The header shows
  the current direction and carries `aria-sort`; the page owns the order
  and builds `patch` (usually the other direction of that field).

  Pass `row_open` (a function of the row) with a `:details` slot to show a
  full-width row directly below each row for which it returns true, with
  the id `<row id>-details`. The caller owns the open state and the
  toggle that changes it. Below `md` the cell shows without a label.
  `row_open` is for list rows only: a stream tracks one DOM id per item, so
  a details row would be orphaned on delete or reset. Passing both raises.

  ## Examples

      <.table id="users" rows={@users}>
        <:col :let={user} label="Id">{user.id}</:col>
        <:col :let={user} label="Username">{user.username}</:col>
      </.table>
  """
  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :row_id, :any, default: nil, doc: "the function for generating the row id"
  attr :row_click, :any, default: nil, doc: "the function for handling phx-click on each row"
  attr :empty, :boolean, default: false, doc: "whether there are no rows to show"

  attr :span_from, :any,
    default: nil,
    doc: "the function returning the column index a row's :span cell starts at, or nil"

  attr :row_open, :any,
    default: nil,
    doc: "the function returning whether a row's :details row is shown"

  attr :row_item, :any,
    default: &Function.identity/1,
    doc: "the function for mapping each row before calling the :col and :action slots"

  slot :col, required: true do
    attr :label, :string
    attr :class, :any

    attr :sort, :map,
      doc:
        "makes the header a sort link: `%{direction: :asc | :desc | nil, patch: path}`, " <>
          "where `patch` is the URL the header patches to"
  end

  slot :action, doc: "the slot for showing user actions in the last table column"
  slot :empty_state, doc: "shown in place of the table when `empty` is true"
  slot :span, doc: "the cell that spans the columns from `span_from` on"
  slot :details, doc: "the full-width row shown below a row when `row_open` returns true"

  def table(%{rows: %Phoenix.LiveView.LiveStream{}, row_open: row_open}) when row_open != nil do
    raise ArgumentError, "table/1 row_open is for list rows only, not a stream"
  end

  def table(assigns) do
    assigns =
      with %{rows: %Phoenix.LiveView.LiveStream{}} <- assigns do
        assign(assigns, row_id: assigns.row_id || fn {id, _item} -> id end)
      end

    ~H"""
    <div :if={@empty && @empty_state != []} class="list-table">
      {render_slot(@empty_state)}
    </div>
    <div :if={!@empty} class="list-table data-table">
      <table>
        <thead>
          <tr>
            <th :for={col <- @col} aria-sort={col[:sort] && aria_sort(col[:sort][:direction])}>
              <.link :if={col[:sort]} patch={col[:sort][:patch]} class="data-table-sort">
                {col[:label]}
                <.icon name={sort_icon(col[:sort][:direction])} class="size-3.5" />
              </.link>
              <%= if !col[:sort] do %>
                {col[:label]}
              <% end %>
            </th>
            <th :if={@action != []}>
              <span class="sr-only">{gettext("Actions")}</span>
            </th>
          </tr>
        </thead>
        <tbody id={@id} phx-update={is_struct(@rows, Phoenix.LiveView.LiveStream) && "stream"}>
          <%= for row <- @rows do %>
            <tr
              id={@row_id && @row_id.(row)}
              class={@row_click && "data-table-row-link"}
            >
              <td
                :for={col <- Enum.take(@col, span_index(@span_from, @row_item.(row), @col))}
                data-label={col[:label]}
                phx-click={@row_click && @row_click.(row)}
                class={col[:class]}
              >
                {render_slot(col, @row_item.(row))}
              </td>
              <td
                :if={span_index(@span_from, @row_item.(row), @col) < length(@col)}
                colspan={length(@col) - span_index(@span_from, @row_item.(row), @col)}
                data-label=""
              >
                {render_slot(@span, @row_item.(row))}
              </td>
              <td :if={@action != []} class="table-actions">
                <div class="flex justify-end gap-2">
                  <%= for action <- @action do %>
                    {render_slot(action, @row_item.(row))}
                  <% end %>
                </div>
              </td>
            </tr>
            <tr
              :if={@row_open && @row_open.(@row_item.(row))}
              id={@row_id && "#{@row_id.(row)}-details"}
              class="data-table-details"
            >
              <td colspan={length(@col) + if(@action != [], do: 1, else: 0)} data-label="">
                {render_slot(@details, @row_item.(row))}
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  defp aria_sort(:asc), do: "ascending"
  defp aria_sort(:desc), do: "descending"
  defp aria_sort(_direction), do: "none"

  defp sort_icon(:asc), do: "hero-chevron-up-mini"
  defp sort_icon(:desc), do: "hero-chevron-down-mini"
  defp sort_icon(_direction), do: "hero-chevron-up-down-mini"

  defp span_index(nil, _item, cols), do: length(cols)
  defp span_index(span_from, item, cols), do: span_from.(item) || length(cols)

  @doc """
  Renders label/value rows. Long values wrap.

  ## Examples

      <.list>
        <:item title="Title">{@post.title}</:item>
        <:item title="Views">{@post.views}</:item>
      </.list>
  """
  slot :item, required: true do
    attr :title, :string, required: true
  end

  def list(assigns) do
    ~H"""
    <dl>
      <div :for={item <- @item} class="detail-row">
        <dt class="detail-label">{item.title}</dt>
        <dd class="detail-value">{render_slot(item)}</dd>
      </div>
    </dl>
    """
  end

  @doc """
  Renders a command or config sample that scrolls inside its own box.
  Each `:line` is a shell command shown after a prompt. Use `:source` for
  a file's contents, with `title` for its name.

  ## Examples

      <.code_block>
        <:line>mix phx.server</:line>
      </.code_block>

      <.code_block title="config/runtime.exs">
        <:source>{@config}</:source>
      </.code_block>
  """
  attr :title, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :line
  slot :source

  def code_block(assigns) do
    ~H"""
    <div class={["code-block", @class]} {@rest}>
      <div :if={@title} class="code-block-title">{@title}</div>
      <pre :if={@source != []} phx-no-format><code>{render_slot(@source)}</code></pre>
      <pre :if={@line != []} phx-no-format><code
        :for={line <- @line}
        class="code-block-prompt block"
      >{render_slot(line)}</code></pre>
    </div>
    """
  end

  @doc """
  Renders an empty state that says what is missing and offers the next
  action.

  ## Examples

      <.empty_state icon="hero-key" title="No API keys yet">
        Create a key to call the API from scripts and services.
        <:actions><.button variant="primary">Create key</.button></:actions>
      </.empty_state>
  """
  attr :icon, :string, default: nil
  attr :title, :string, default: nil
  attr :rest, :global
  slot :actions
  slot :inner_block, required: true

  def empty_state(assigns) do
    ~H"""
    <div class="ui-empty-state" {@rest}>
      <div :if={@icon} class="ui-empty-state-icon">
        <.icon name={@icon} class="size-7" />
      </div>
      <h2 :if={@title} class="text-sm font-semibold">{@title}</h2>
      <p class="mt-1 max-w-sm text-sm text-muted">{render_slot(@inner_block)}</p>
      <div :if={@actions != []} class="mt-5">{render_slot(@actions)}</div>
    </div>
    """
  end

  @doc """
  Renders a square avatar for a person or an account: the image at `src`,
  or the first letter of `name`. It is decorative, so show the name beside
  it.

  ## Examples

      <.avatar name={@account.name} />
      <.avatar name={@user.email} src={@user.avatar_url} size="sm" />
  """
  attr :name, :string, required: true
  attr :src, :string, default: nil
  attr :size, :string, default: "md", values: ~w(sm md)
  attr :class, :any, default: nil

  def avatar(assigns) do
    ~H"""
    <span aria-hidden="true" class={["ui-avatar", "ui-avatar-#{@size}", @class]}>
      <img :if={@src} src={@src} alt="" />
      <span :if={!@src}>{initial(@name)}</span>
    </span>
    """
  end

  defp initial(name), do: String.upcase(String.first(name) || "?")

  @doc """
  Renders numbered steps in order, such as a setup guide. Each `:step` has
  a `title`; its content is the explanation, shown muted, and may hold a
  `code_block/1` or a link.

  A step's `state` marks progress: `done` shows a check, `current` marks
  the step to do now, and a step without one is shown by its number.

  ## Examples

      <.steps>
        <:step title="Create an API key" state="done">A key authenticates requests.</:step>
        <:step title="Call the API" state="current">Send a request with the key.</:step>
      </.steps>
  """
  slot :step, required: true do
    attr :title, :string, required: true
    attr :state, :string, values: ~w(done current)
  end

  def steps(assigns) do
    ~H"""
    <ol class="ui-steps">
      <li
        :for={{step, index} <- Enum.with_index(@step, 1)}
        class={["ui-step", step[:state] && "ui-step-#{step[:state]}"]}
        aria-current={step[:state] == "current" && "step"}
      >
        <span class="ui-step-marker" aria-hidden="true">
          <.icon :if={step[:state] == "done"} name="hero-check-micro" class="size-3.5" />
          <span :if={step[:state] != "done"}>{index}</span>
        </span>
        <div class="min-w-0 flex-1">
          <p class="font-medium">
            <span :if={step[:state] == "done"} class="sr-only">{gettext("Done:")}</span>
            {step.title}
          </p>
          <div :if={step.inner_block} class="ui-step-body">{render_slot(step)}</div>
        </div>
      </li>
    </ol>
    """
  end

  @doc """
  Renders key numbers as tiles in one bordered grid, such as requests
  today or active members. Each `:stat` has a `label`; its content is the
  value, and `description` adds a muted line such as a comparison.

  ## Examples

      <.stats>
        <:stat label="Members">12</:stat>
        <:stat label="Requests today" description="+8% on yesterday">4,210</:stat>
      </.stats>
  """
  attr :class, :any, default: nil

  slot :stat, required: true do
    attr :label, :string, required: true
    attr :description, :string
  end

  def stats(assigns) do
    ~H"""
    <dl class={["ui-stats", @class]}>
      <div :for={stat <- @stat} class="ui-stat">
        <dt class="ui-stat-label">{stat.label}</dt>
        <dd class="ui-stat-value">{render_slot(stat)}</dd>
        <dd :if={stat[:description]} class="ui-stat-description">{stat.description}</dd>
      </div>
    </dl>
    """
  end

  @doc """
  Renders events in order as a vertical timeline, such as a record's
  history. Each `:item` has an `at` time (a `DateTime` or a UTC
  `NaiveDateTime`), shown as `YYYY-MM-DD HH:MM UTC`, and an optional
  `icon`; its content says what happened. Pass items newest first or
  oldest first; the order is kept.

  ## Examples

      <.timeline>
        <:item at={@key.inserted_at} icon="hero-key-mini">Key created</:item>
        <:item at={@key.revoked_at}>Key revoked by <strong>Ada</strong></:item>
      </.timeline>
  """
  attr :class, :any, default: nil

  slot :item, required: true do
    attr :at, :any, required: true
    attr :icon, :string
  end

  def timeline(assigns) do
    ~H"""
    <ol class={["ui-timeline", @class]}>
      <li :for={item <- @item} class="ui-timeline-item">
        <span class="ui-timeline-marker" aria-hidden="true">
          <.icon :if={item[:icon]} name={item.icon} class="size-3.5" />
          <span :if={!item[:icon]} class="ui-timeline-dot" />
        </span>
        <div class="min-w-0 flex-1">
          <div class="text-sm">{render_slot(item)}</div>
          <time datetime={iso8601(utc(item.at))} class="font-mono text-xs text-muted">
            {Calendar.strftime(utc(item.at), "%Y-%m-%d %H:%M UTC")}
          </time>
        </div>
      </li>
    </ol>
    """
  end

  defp utc(%DateTime{} = at), do: DateTime.shift_zone!(at, "Etc/UTC")
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp iso8601(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  @doc """
  Renders the "Load more" button under a list that loads its next page by
  cursor. Render it only while there is more to load, and pass the event
  that loads it.

  ## Examples

      <.load_more :if={@cursor} id="load-more" phx-click="load-more" />
  """
  attr :id, :string, required: true
  attr :label, :string, default: "Load more"
  attr :rest, :global, include: ~w(phx-target)

  def load_more(assigns) do
    ~H"""
    <div class="flex justify-center">
      <.button id={@id} variant="outline" phx-disable-with={gettext("Loading...")} {@rest}>
        {@label}
      </.button>
    </div>
    """
  end

  @doc """
  Renders an accordion: a stack of sections that each open to show more,
  such as questions and answers or settings grouped by area.

  Each section is a native `<details>`, so it opens and closes in the
  browser with no server round-trip, and a LiveView patch keeps it as the
  person left it. With `exclusive`, opening a section closes the one that
  was open. An `:item` with `open` starts open.

  ## Examples

      <.accordion id="faq" exclusive>
        <:item title="Who can see an API key?" open>
          Only the member who created it, and admins with Manage API keys.
        </:item>
        <:item title="Can I rotate a key?">Create a new key, then revoke the old one.</:item>
      </.accordion>
  """
  attr :id, :string, required: true
  attr :exclusive, :boolean, default: false, doc: "at most one section open at a time"
  attr :class, :any, default: nil

  slot :item, required: true do
    attr :title, :string, required: true
    attr :open, :boolean
  end

  def accordion(assigns) do
    ~H"""
    <div id={@id} class={["ui-accordion", @class]}>
      <details
        :for={{item, index} <- Enum.with_index(@item)}
        id={"#{@id}-#{index}"}
        name={@exclusive && @id}
        open={item[:open]}
        class="ui-accordion-item"
        phx-mounted={JS.ignore_attributes("open")}
      >
        <summary class="ui-accordion-summary">
          <span class="min-w-0 flex-1">{item.title}</span>
          <.icon name="hero-plus-mini" class="ui-accordion-marker size-4" />
        </summary>
        <div class="ui-accordion-body">{render_slot(item)}</div>
      </details>
    </div>
    """
  end
end
