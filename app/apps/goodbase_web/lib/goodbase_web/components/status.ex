defmodule GoodBaseWeb.Components.Status do
  @moduledoc """
  The status pattern: telling a person something. Flash messages, notices
  that stay on the page, status badges, literal tags and the spinner.

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. Components here take generic attributes and
  slots and know nothing about any feature; a page maps its records to them.
  """
  use Phoenix.Component
  use Gettext, backend: GoodBaseWeb.Gettext

  import GoodBaseWeb.CoreComponents

  alias Phoenix.LiveView.JS

  @doc """
  Renders flash notices.

  ## Examples

      <.flash kind={:info} flash={@flash} />
      <.flash
        id="welcome-back"
        kind={:info}
        phx-mounted={show(%JS{}, "#welcome-back", "flex") |> JS.remove_attribute("hidden")}
        hidden
      >
        Welcome Back!
      </.flash>
  """
  attr :id, :string, doc: "the optional id of flash container"
  attr :flash, :map, default: %{}, doc: "the map of flash messages to display"
  attr :title, :string, default: nil
  attr :kind, :atom, values: [:info, :error], doc: "used for styling and flash lookup"
  attr :rest, :global, doc: "the arbitrary HTML attributes to add to the flash container"

  slot :inner_block, doc: "the optional inner block that renders the flash message"

  def flash(assigns) do
    assigns = assign_new(assigns, :id, fn -> "flash-#{assigns.kind}" end)

    ~H"""
    <div
      :if={msg = render_slot(@inner_block) || Phoenix.Flash.get(@flash, @kind)}
      id={@id}
      phx-click={JS.push("lv:clear-flash", value: %{key: @kind}) |> hide("##{@id}")}
      role="alert"
      class={["flash", "flash-#{@kind}"]}
      {@rest}
    >
      <.icon :if={@kind == :info} name="hero-information-circle" class="flash-icon size-4" />
      <.icon :if={@kind == :error} name="hero-exclamation-circle" class="flash-icon size-4" />
      <div class="min-w-0 flex-1">
        <p :if={@title} class="font-semibold">{@title}</p>
        <p class="break-words">{msg}</p>
      </div>
      <button type="button" class="text-muted hover:text-base-content" aria-label={gettext("close")}>
        <.icon name="hero-x-mark" class="size-4" />
      </button>
    </div>
    """
  end

  @doc """
  Renders an inline notice that stays on the page, unlike a flash.

  Kinds: `neutral` (the default), `info`, `warning`, and `error` for a
  failure the page keeps showing, such as a sync that stopped. Write what
  went wrong and what to do next; the colour only supports it.

  `:title` adds a short heading in the section-heading style, and
  `:actions` puts buttons (`size="sm"`) at the notice's end, which move
  under the text on narrow screens.

  ## Examples

      <.notice kind="warning">Copy the key now. It is not shown again.</.notice>

      <.notice kind="error">
        <:title>Sync stopped</:title>
        The provider refused our token at 14:02 UTC. Reconnect to resume.
        <:actions><.button size="sm" variant="outline">Reconnect</.button></:actions>
      </.notice>
  """
  attr :kind, :string, default: "neutral", values: ~w(neutral info warning error)
  attr :class, :any, default: nil
  attr :rest, :global
  slot :title
  slot :actions
  slot :inner_block, required: true

  def notice(assigns) do
    ~H"""
    <div class={["ui-notice", "ui-notice-#{@kind}", @class]} {@rest}>
      <.icon :if={notice_icon(@kind)} name={notice_icon(@kind)} class="ui-notice-icon size-4" />
      <div class="ui-notice-body">
        <div class="min-w-0 flex-1">
          <p :if={@title != []} class="ui-notice-title">{render_slot(@title)}</p>
          {render_slot(@inner_block)}
        </div>
        <div :if={@actions != []} class="ui-notice-actions">{render_slot(@actions)}</div>
      </div>
    </div>
    """
  end

  defp notice_icon("info"), do: "hero-information-circle-mini"
  defp notice_icon("warning"), do: "hero-exclamation-triangle-mini"
  defp notice_icon("error"), do: "hero-x-circle-mini"
  defp notice_icon(_kind), do: nil

  @doc """
  Renders a progress bar with a visible label and a readout, for work with
  a known size: an import, an upload, steps of a setup.

  Leave `value` nil while the size is not known yet; the bar then sweeps
  (it holds still under reduced motion) and the readout is hidden. `kind="error"`
  marks work that stopped; say why in the label or beside it. The readout
  is a percentage when `max` is 100 and `value / max` otherwise.

  ## Examples

      <.progress id="import-progress" label="Importing contacts" value={420} max={1_200} />
      <.progress id="upload" label="Uploading report.pdf" value={64} />
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil, doc: "a number from 0 to `max`, or nil when not known"
  attr :max, :any, default: 100
  attr :kind, :string, default: "primary", values: ~w(primary error)
  attr :class, :any, default: nil

  def progress(assigns) do
    value = assigns.value && min(max(assigns.value, 0), assigns.max)

    assigns =
      assign(assigns,
        value: value,
        percent: value && Float.round(value / assigns.max * 100, 1),
        readout:
          value &&
            if(assigns.max == 100,
              do: "#{round(value)}%",
              else: "#{value} / #{assigns.max}"
            )
      )

    ~H"""
    <div class={["ui-progress-field", "ui-progress-#{@kind}", @class]}>
      <div class="ui-progress-head">
        <span id={"#{@id}-label"}>{@label}</span>
        <span :if={@readout} class="ui-progress-readout">{@readout}</span>
      </div>
      <div
        id={@id}
        role="progressbar"
        aria-labelledby={"#{@id}-label"}
        aria-valuemin="0"
        aria-valuemax={@max}
        aria-valuenow={@value}
        aria-valuetext={@readout}
        class={["ui-progress-track", is_nil(@value) && "ui-progress-indeterminate"]}
      >
        <div class="ui-progress-bar" style={@percent && "width: #{@percent}%"}></div>
      </div>
    </div>
    """
  end

  @doc """
  Renders a placeholder block in the shape of content that is still
  loading, with a slow pulse. Use it in the `:loading` slot of
  `Phoenix.Component.async_result/1`, shaped like what will replace it.

  Shapes: `line` (a line of text; set its width with `class`), `block` (an
  area; set width and height) and `avatar` (a square initials mark; set
  its size). It is
  hidden from screen readers: mark the region that is loading
  `aria-busy="true"` instead.

  ## Examples

      <.skeleton class="w-48" />
      <.skeleton shape="block" class="h-24 w-full" />
  """
  attr :shape, :string, default: "line", values: ~w(line block avatar)
  attr :class, :any, default: nil
  attr :rest, :global

  def skeleton(assigns) do
    ~H"""
    <div aria-hidden="true" class={["ui-skeleton", "ui-skeleton-#{@shape}", @class]} {@rest}></div>
    """
  end

  @doc """
  Renders a status or tag. Write the status in words, in sentence case: the
  colour only supports it.

  Kinds: `neutral` (the default), `primary` (positive or current), `error`.

  ## Examples

      <.status_badge kind="primary" dot>Active</.status_badge>
  """
  attr :kind, :string, default: "neutral", values: ~w(neutral primary error)
  attr :dot, :boolean, default: false
  attr :rest, :global
  slot :inner_block, required: true

  def status_badge(assigns) do
    ~H"""
    <span class={["status-badge", "status-badge-#{@kind}"]} {@rest}>
      <span :if={@dot} aria-hidden="true" class="size-1.5 rounded-full bg-current"></span>
      {render_slot(@inner_block)}
    </span>
    """
  end

  @doc """
  Renders a short literal value, such as a key prefix or a step number, as
  code. Unlike `status_badge/1` it keeps the value's own casing.

  ## Examples

      <.tag>pk_live_ab12…</.tag>
  """
  attr :rest, :global
  slot :inner_block, required: true

  def tag(assigns) do
    ~H"""
    <code class="tag-badge" {@rest}>{render_slot(@inner_block)}</code>
    """
  end

  @doc """
  Renders a spinning icon that says work is under way. It turns only when
  the person allows motion.

  Beside words that already say what is happening, leave out `label` and
  it is hidden from screen readers. Alone, give it a `label`, which it
  announces as a status.

  ## Examples

      Attempting to reconnect <.spinner />
      <.spinner label="Loading entries" />
  """
  attr :label, :string, default: nil
  attr :class, :any, default: "size-3"

  def spinner(assigns) do
    ~H"""
    <span :if={!@label} aria-hidden="true" class="ui-spinner">
      <.icon name="hero-arrow-path" class={[@class, "motion-safe:animate-spin"]} />
    </span>
    <span :if={@label} role="status" class="ui-spinner">
      <.icon name="hero-arrow-path" class={[@class, "motion-safe:animate-spin"]} />
      <span class="sr-only">{@label}</span>
    </span>
    """
  end
end
