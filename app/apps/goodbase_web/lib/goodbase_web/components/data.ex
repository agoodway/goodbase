defmodule GoodBaseWeb.Components.Data do
  @moduledoc """
  The data pattern: showing records. Tables, label/value lists, avatars,
  numbered steps and live plans, concurrent run lists, stat tiles, timelines,
  code and config samples, the empty state shown when there is nothing to
  list, and the button that loads the next page.

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. Components here take generic attributes and
  slots and know nothing about any feature; a page maps its records to them.
  """
  use Phoenix.Component
  use Gettext, backend: GoodBaseWeb.Gettext

  import GoodBaseWeb.CoreComponents
  import GoodBaseWeb.Components.Actions
  import GoodBaseWeb.Components.Status, only: [spinner: 1]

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
  a file's contents, with `title` for its name, `language` for a header label,
  and `copy` (with `id`) for a built-in copy button.

  ## Examples

      <.code_block id="run-server" language="bash" copy="mix phx.server">
        <:line>mix phx.server</:line>
      </.code_block>

      <.code_block id="runtime-cfg" title="config/runtime.exs" language="elixir" copy={@config}>
        <:source>{@config}</:source>
      </.code_block>
  """
  attr :id, :string, default: nil, doc: "required when `copy` is set, for the copy button's id"
  attr :title, :string, default: nil
  attr :language, :string, default: nil, doc: "short language label shown in the header"
  attr :copy, :string, default: nil, doc: "exact plain text copied by the header copy button"
  attr :copy_label, :string, default: "Copy code", doc: "accessible name for the copy button"
  attr :class, :any, default: nil
  attr :rest, :global
  slot :line
  slot :source

  def code_block(%{copy: copy, id: nil}) when not is_nil(copy) do
    raise ArgumentError, "code_block/1 requires an :id when :copy is set"
  end

  def code_block(assigns) do
    assigns =
      assign(
        assigns,
        :has_header?,
        assigns.title != nil or assigns.language != nil or assigns.copy != nil
      )

    ~H"""
    <div id={@id} class={["code-block", @class]} {@rest}>
      <div :if={@has_header?} class="code-block-header">
        <span :if={@title} class="code-block-title">{@title}</span>
        <span :if={@language || @copy} class="code-block-meta">
          <span :if={@language} class="code-block-lang">{@language}</span>
          <.copy_button
            :if={@copy}
            id={"#{@id}-copy"}
            value={@copy}
            label={@copy_label}
            class="code-block-copy"
          />
        </span>
      </div>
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
  Renders numbered steps in order, such as a setup guide or an agent's live
  task plan. Each `:step` has a `title`; its content is the explanation, shown
  muted, and may hold a `code_block/1` or a link.

  A step's `state` marks progress: `done` shows a check, `current` marks
  the step to do now, `running` shows an active spinner, `error` marks a
  failed step, and a step without one is shown by its number.

  Pass `collapsible` (with `id`) to wrap the steps in a bordered native
  `<details>` panel with a `done / total` summary counter; `compact` tightens
  vertical spacing for inline thread plans.

  ## Examples

      <.steps>
        <:step title="Create an API key" state="done">A key authenticates requests.</:step>
        <:step title="Call the API" state="current">Send a request with the key.</:step>
      </.steps>

      <.steps id="agent-plan" title="Plan" collapsible compact>
        <:step title="Inspect middleware" state="done" />
        <:step title="Pin HS256 allowlist" state="running" />
        <:step title="Run mix precommit" />
      </.steps>
  """
  attr :id, :string, default: nil, doc: "required when `collapsible` is true"
  attr :title, :string, default: nil, doc: "header label when rendered with `collapsible`"
  attr :collapsible, :boolean, default: false, doc: "wraps steps in a bordered `<details>` panel"
  attr :open, :boolean, default: true, doc: "initial open state when `collapsible` is true"
  attr :compact, :boolean, default: false, doc: "tighter vertical rhythm for inline plans"
  attr :class, :any, default: nil

  slot :step, required: true do
    attr :title, :string, required: true
    attr :state, :string, values: ~w(done current running error)
  end

  def steps(%{collapsible: true, id: nil}) do
    raise ArgumentError, "steps/1 requires an :id when :collapsible is true"
  end

  def steps(%{collapsible: true} = assigns) do
    done_count = Enum.count(assigns.step, &(&1[:state] == "done"))
    assigns = assign(assigns, :done_count, done_count)

    ~H"""
    <details
      id={@id}
      open={@open}
      phx-mounted={JS.ignore_attributes("open")}
      class={["ui-steps-box", @class]}
    >
      <summary class="ui-steps-summary">
        <.icon name="hero-chevron-right-micro" class="ui-steps-chevron size-3.5" />
        <span class="ui-steps-title">{@title || gettext("Steps")}</span>
        <span class="ui-steps-count">
          {@done_count} / {length(@step)} {gettext("done")}
        </span>
      </summary>
      <div class="ui-steps-panel">
        <.steps_list step={@step} compact={@compact} />
      </div>
    </details>
    """
  end

  def steps(assigns) do
    ~H"""
    <.steps_list id={@id} step={@step} compact={@compact} class={@class} />
    """
  end

  attr :id, :string, default: nil
  attr :step, :list, required: true
  attr :compact, :boolean, default: false
  attr :class, :any, default: nil

  defp steps_list(assigns) do
    ~H"""
    <ol id={@id} class={["ui-steps", @compact && "ui-steps-compact", @class]}>
      <li
        :for={{step, index} <- Enum.with_index(@step, 1)}
        class={["ui-step", step[:state] && "ui-step-#{step[:state]}"]}
        aria-current={step[:state] in ~w(current running) && "step"}
      >
        <span class="ui-step-marker" aria-hidden="true">
          <.icon :if={step[:state] == "done"} name="hero-check-micro" class="size-3.5" />
          <.spinner :if={step[:state] == "running"} class="size-3" />
          <.icon :if={step[:state] == "error"} name="hero-x-mark-micro" class="size-3.5" />
          <span :if={step[:state] not in ~w(done running error)}>{index}</span>
        </span>
        <div class="min-w-0 flex-1">
          <p class="font-medium">
            <span :for={sr <- List.wrap(step_sr_label(step[:state]))} class="sr-only">{sr}</span>
            {step.title}
          </p>
          <div :if={step.inner_block} class="ui-step-body">{render_slot(step)}</div>
        </div>
      </li>
    </ol>
    """
  end

  defp step_sr_label("done"), do: gettext("Done:")
  defp step_sr_label("running"), do: gettext("In progress:")
  defp step_sr_label("error"), do: gettext("Failed:")
  defp step_sr_label(_state), do: nil

  @doc """
  Renders a compact list of concurrent runs, tool calls, or background jobs
  with each row's status, current step, and tabular monospace elapsed time.

  A `:run` slot with an inner block renders as a native `<details>` row that
  expands to reveal its output or parameters and requires a stable `:id` so
  `JS.ignore_attributes("open")` stays bound to the right row across updates;
  a self-closing `:run` renders as a plain non-interactive row.

  ## Examples

      <.run_list id="agent-runs" title="Agent runs" summary="1 active">
        <:run id="run-1" label="Search middleware" status="running" detail="Reading jwt.ex" elapsed="4s" />
        <:run id="run-2" label="Check test suite" status="done" detail="14 passed" elapsed="2s">
          <.code_block><:line>mix test test/auth_test.exs</:line></.code_block>
        </:run>
      </.run_list>
  """
  attr :id, :string, required: true
  attr :title, :string, default: nil, doc: "optional header title"
  attr :summary, :string, default: nil, doc: "optional right-aligned monospace summary"
  attr :class, :any, default: nil
  attr :rest, :global

  slot :run, required: true do
    attr :id, :string, doc: "stable DOM id; required when the run has inner details"
    attr :label, :string, required: true
    attr :status, :string, required: true, values: ~w(pending running done error)
    attr :detail, :string, doc: "short muted current-step or result note"
    attr :elapsed, :string, doc: "formatted monospace duration such as \"4.2s\""
    attr :open, :boolean, doc: "initial open state when the run has inner details"
  end

  def run_list(assigns) do
    if Enum.any?(assigns.run, &(&1.inner_block && is_nil(&1[:id]))) do
      raise ArgumentError, "run_list/1 requires an :id on expandable :run slots"
    end

    ~H"""
    <div id={@id} class={["ui-run-list", @class]} {@rest}>
      <div :if={@title || @summary} class="ui-run-list-header">
        <span :if={@title} class="ui-run-list-title">{@title}</span>
        <span :if={@summary} class="ui-run-list-summary">{@summary}</span>
      </div>
      <div class="ui-run-items">
        <%= for run <- @run do %>
          <details
            :if={run.inner_block}
            id={run.id}
            open={run[:open]}
            phx-mounted={JS.ignore_attributes("open")}
            class="ui-run-item ui-run-expandable"
          >
            <summary class="ui-run-row">
              <.run_row_content run={run} expandable />
            </summary>
            <div class="ui-run-details">{render_slot(run)}</div>
          </details>
          <div :if={!run.inner_block} id={run[:id]} class="ui-run-item">
            <div class="ui-run-row">
              <.run_row_content run={run} />
            </div>
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  attr :run, :map, required: true
  attr :expandable, :boolean, default: false

  defp run_row_content(assigns) do
    ~H"""
    <span class={["ui-run-status", "ui-run-status-#{@run.status}"]}>
      <span :if={@run.status == "pending"} aria-hidden="true" class="ui-run-dot" />
      <.spinner :if={@run.status == "running"} class="size-3.5" />
      <.icon :if={@run.status == "done"} name="hero-check-micro" class="size-3.5" />
      <.icon :if={@run.status == "error"} name="hero-x-mark-micro" class="size-3.5" />
      <span class="sr-only">{run_status_label(@run.status)}</span>
    </span>
    <span class="ui-run-main">
      <span class="ui-run-label">{@run.label}</span>
      <span :if={@run[:detail]} class="ui-run-detail">{@run.detail}</span>
    </span>
    <span :if={@run[:elapsed]} class="ui-run-elapsed">{@run.elapsed}</span>
    <.icon :if={@expandable} name="hero-chevron-right-micro" class="ui-run-chevron size-3.5" />
    """
  end

  defp run_status_label("pending"), do: gettext("Pending")
  defp run_status_label("running"), do: gettext("Running")
  defp run_status_label("done"), do: gettext("Done")
  defp run_status_label("error"), do: gettext("Failed")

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
          Nobody. It is shown once, when it is created.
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
