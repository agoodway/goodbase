defmodule GoodBaseWeb.Components.Page do
  @moduledoc """
  The page structure pattern: the page title, card sections and the
  breadcrumb trail.

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. Components here take generic attributes and
  slots and know nothing about any feature; a page maps its records to them.
  """
  use Phoenix.Component
  use Gettext, backend: GoodBaseWeb.Gettext

  import GoodBaseWeb.CoreComponents
  import GoodBaseWeb.Components.Actions

  @doc """
  Renders the page title, with an optional icon, subtitle and actions. It
  has no bottom border; the panel that follows owns its border.

  ## Examples

      <.header icon="hero-key">
        API keys
        <:subtitle>Keys authenticate API requests as you.</:subtitle>
        <:actions><.button variant="primary" size="sm">Create key</.button></:actions>
      </.header>
  """
  attr :icon, :string, default: nil
  slot :inner_block, required: true
  slot :subtitle
  slot :actions

  def header(assigns) do
    ~H"""
    <header class="flex flex-wrap items-center justify-between gap-4">
      <div class="flex min-w-0 items-center gap-3 sm:gap-4">
        <div :if={@icon} class="ui-header-icon">
          <.icon name={@icon} class="size-4 sm:size-5" />
        </div>
        <div class="min-w-0">
          <h1 class="text-base font-semibold text-base-content sm:text-lg">
            {render_slot(@inner_block)}
          </h1>
          <p :if={@subtitle != []} class="mt-0.5 text-sm text-muted">
            {render_slot(@subtitle)}
          </p>
        </div>
      </div>
      <div :if={@actions != []} class="flex shrink-0 flex-wrap items-center gap-2">
        {render_slot(@actions)}
      </div>
    </header>
    """
  end

  @doc """
  Renders a card section with an optional title.

  ## Examples

      <.panel title="Email" icon="hero-envelope">
        ...
      </.panel>
  """
  attr :title, :string, default: nil
  attr :icon, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :actions
  slot :inner_block, required: true

  def panel(assigns) do
    ~H"""
    <section class={["section-card", @class]} {@rest}>
      <header :if={@title} class="section-card-header">
        <.icon :if={@icon} name={@icon} class="size-4 shrink-0" />
        <h2>{@title}</h2>
        <div :if={@actions != []} class="ml-auto">{render_slot(@actions)}</div>
      </header>
      <div class="section-card-body">{render_slot(@inner_block)}</div>
    </section>
    """
  end

  @doc """
  Renders breadcrumbs for dashboard navigation. Below the `sm` breakpoint only
  the last two items show, and the earlier ones stay available to screen
  readers. The current page shrinks last, so its label stays whole.

  An item with a `:menu` (a list of `%{label, to}` maps, one of them
  `current: true`) gets a chevron after its label that opens a menu of
  links, such as a switcher between sibling records.

  ## Examples

      <.breadcrumbs items={[
        %{label: "Dashboard", to: ~p"/dashboard/accounts/\#{@account.slug}"},
        %{label: "API keys"}
      ]} />
  """
  attr :items, :list, required: true

  def breadcrumbs(assigns) do
    assigns = assign(assigns, :phone_from, length(assigns.items) - 2)

    ~H"""
    <nav aria-label="Breadcrumb" class="min-w-0">
      <ol class="flex min-w-0 items-center gap-2 font-mono text-xs text-muted">
        <li
          :for={{item, idx} <- Enum.with_index(@items)}
          class={[
            "flex min-w-0 items-center gap-2",
            idx < @phone_from && "sr-only focus-within:not-sr-only sm:not-sr-only",
            idx == @phone_from + 1 && "max-w-full shrink-0"
          ]}
        >
          <span
            :if={idx > 0}
            aria-hidden="true"
            class={idx == @phone_from && "hidden sm:inline"}
          >
            /
          </span>
          <.link
            :if={Map.has_key?(item, :to)}
            navigate={item.to}
            class="truncate transition-colors hover:text-base-content"
          >
            {item.label}
          </.link>
          <span
            :if={!Map.has_key?(item, :to)}
            aria-current="page"
            class="truncate text-base-content"
          >
            {item.label}
          </span>
          <.menu
            :if={Map.has_key?(item, :menu)}
            label={"Switch from #{item.label}"}
            position="start"
            class="-mx-1.5 shrink-0"
            trigger_class="p-0.5 hover:text-base-content"
            panel_class="z-40 mt-1 max-h-80 w-56 overflow-y-auto"
          >
            <:trigger>
              <.icon name="hero-chevron-up-down-micro" class="size-3.5 shrink-0" />
            </:trigger>
            <li :for={entry <- item.menu}>
              <.link
                navigate={entry.to}
                class="menu-item"
                aria-current={entry[:current] && "true"}
              >
                <span class="min-w-0 flex-1 truncate">{entry.label}</span>
                <.icon
                  :if={entry[:current]}
                  name="hero-check-mini"
                  class="size-4 shrink-0 text-primary"
                />
              </.link>
            </li>
          </.menu>
        </li>
      </ol>
    </nav>
    """
  end
end
