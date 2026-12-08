defmodule GoodBaseWeb.Components.Status do
  @moduledoc """
  The status pattern: telling a person something. Flash messages, notices
  that stay on the page, status badges and literal tags.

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
        phx-mounted={show("#welcome-back") |> JS.remove_attribute("hidden")}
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

  ## Examples

      <.notice kind="warning">Copy the key now. It is not shown again.</.notice>
  """
  attr :kind, :string, default: "neutral", values: ~w(neutral info warning)
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def notice(assigns) do
    ~H"""
    <div class={["ui-notice", "ui-notice-#{@kind}", @class]} {@rest}>
      <.icon
        :if={@kind == "info"}
        name="hero-information-circle-mini"
        class="ui-notice-icon size-4"
      />
      <.icon
        :if={@kind == "warning"}
        name="hero-exclamation-triangle-mini"
        class="ui-notice-icon size-4"
      />
      <div class="min-w-0 flex-1">{render_slot(@inner_block)}</div>
    </div>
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
end
