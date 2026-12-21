defmodule GoodBaseWeb.Components.Actions do
  @moduledoc """
  The actions pattern: controls a person uses to make something happen or
  open something. Buttons and links, the copy button, menus, popovers and
  split buttons.

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. Components here take generic attributes and
  slots and know nothing about any feature; a page maps its records to them.
  """
  use Phoenix.Component
  use Gettext, backend: GoodBaseWeb.Gettext

  import GoodBaseWeb.CoreComponents

  alias Phoenix.LiveView.JS

  @doc """
  Renders a button, or a link styled as one when given `href`, `navigate`
  or `patch`.

  Variants:

    * `primary` - the page's or dialog's one main action
    * `soft` - the default, for secondary actions
    * `ghost` - quiet row and header actions
    * `outline` - quiet bordered actions such as pagers and retries
    * `danger` - the confirm button of a destructive dialog

  Use `size="sm"` in rows, toolbars and headers. `class` is added to the
  variant's classes; pass it for layout (width, margin) only.

  ## Examples

      <.button>Send</.button>
      <.button phx-click="go" variant="primary">Send</.button>
      <.button navigate={~p"/"} variant="ghost" size="sm">Home</.button>
  """
  attr :rest, :global,
    include:
      ~w(href navigate patch method download name value disabled type popovertarget rel target)

  attr :class, :any, default: nil
  attr :variant, :string, default: "soft", values: ~w(primary soft ghost outline danger)
  attr :size, :string, default: "md", values: ~w(sm md)
  attr :icon, :string, default: nil
  slot :inner_block, required: true

  def button(%{rest: rest} = assigns) do
    assigns =
      assign(assigns, :classes, [
        "ui-button",
        "ui-button-#{assigns.variant}",
        "ui-button-#{assigns.size}",
        assigns.class
      ])

    if rest[:href] || rest[:navigate] || rest[:patch] do
      ~H"""
      <.link class={@classes} {@rest}>
        <.icon :if={@icon} name={@icon} class="size-4 shrink-0" />
        {render_slot(@inner_block)}
      </.link>
      """
    else
      ~H"""
      <button class={@classes} {@rest}>
        <.icon :if={@icon} name={@icon} class="size-4 shrink-0" />
        {render_slot(@inner_block)}
      </button>
      """
    end
  end

  @doc """
  Renders a link inside running text.

  ## Examples

      <.text_link navigate={~p"/users/register"}>Sign up</.text_link>
  """
  attr :rest, :global, include: ~w(href navigate patch method download target rel title)
  slot :inner_block, required: true

  def text_link(assigns) do
    ~H"""
    <.link class="ui-link" {@rest}>{render_slot(@inner_block)}</.link>
    """
  end

  @doc """
  Renders a button that copies `value` to the clipboard, such as an id,
  a commit, a test file path or an API query. `label` is its accessible
  name ("Copy commit"); give a visible text as the inner block, or leave it
  out for an icon-only button. After a click the icon turns into a check
  and screen readers hear "Copied" for 2 seconds.

  When the browser refuses the Clipboard API, as it does in a frame not
  allowed `clipboard-write`, the button copies through a hidden text area
  instead. When that fails too, the icon turns into a cross and the button
  says "Copy failed: select the text and copy it".

  ## Examples

      <.copy_button id="copy-commit" value={@run.source_commit} label="Copy commit" />
      <.copy_button id="copy-query" value={@query} label="Copy API query">Copy</.copy_button>
  """
  attr :id, :string, required: true
  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :class, :any, default: nil
  slot :inner_block

  def copy_button(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      class={["copy-button group", @class]}
      phx-hook=".CopyButton"
      phx-update="ignore"
      data-copy-value={@value}
      aria-label={@label}
      title={@label}
    >
      <.icon
        name="hero-clipboard-document-micro"
        class="size-4 shrink-0 group-data-[copied]:hidden group-data-[copy-failed]:hidden"
      />
      <.icon
        name="hero-check-micro"
        class="hidden size-4 shrink-0 text-primary group-data-[copied]:inline-block"
      />
      <.icon
        name="hero-x-mark-micro"
        class="hidden size-4 shrink-0 text-error group-data-[copy-failed]:inline-block"
      />
      <span :if={@inner_block != []}>{render_slot(@inner_block)}</span>
      <span class="sr-only" aria-live="polite" data-copy-status></span>
    </button>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyButton">
      export default {
        mounted() {
          this.label = this.el.title;
          this.el.addEventListener("click", () => {
            const status = this.el.querySelector("[data-copy-status]");
            const value = this.el.dataset.copyValue;
            const show = (copied) => {
              const text = copied ? "Copied" : "Copy failed: select the text and copy it";
              this.el.dataset[copied ? "copied" : "copyFailed"] = "true";
              this.el.title = copied ? this.label : text;
              status.textContent = text;
              clearTimeout(this.timer);
              this.timer = setTimeout(() => {
                delete this.el.dataset.copied;
                delete this.el.dataset.copyFailed;
                this.el.title = this.label;
                status.textContent = "";
              }, copied ? 2000 : 5000);
            };
            // A text area next to the button, so it stays inside an open
            // modal dialog, where the rest of the page is inert.
            const fallback = () => {
              const area = document.createElement("textarea");
              area.value = value;
              area.setAttribute("readonly", "");
              area.style.cssText = "position:fixed;top:0;left:0;opacity:0;";
              this.el.parentNode.insertBefore(area, this.el);
              area.select();
              let copied = false;
              try { copied = document.execCommand("copy"); } catch (_error) {}
              area.remove();
              this.el.focus();
              return copied;
            };
            const write = navigator.clipboard && navigator.clipboard.writeText
              ? navigator.clipboard.writeText(value)
              : Promise.reject(new Error("no clipboard"));
            write.then(() => show(true)).catch(() => show(fallback()));
          });
        },
        destroyed() { clearTimeout(this.timer); }
      }
    </script>
    """
  end

  @doc """
  Renders a menu of links and actions that opens from a trigger.

  The panel is a `popover/1` (id `id`, trigger `<id>-trigger`), so it sits
  in the top layer and closes on Escape or a click outside. Opening it moves
  focus to the current item (`aria-current="true"`) or the first one; the
  arrow keys, Home and End move between items, typing a letter jumps to the
  next item starting with it, and choosing an item closes the menu. Focus
  returns to the trigger when the menu closes.

  The inner block is the menu's `<li>` items; give the links and buttons in
  them the `menu-item` class. `menu_label/1` heads a group of items and
  `menu_separator/1` divides groups.

  `position` places the panel below the trigger's `start` or `end`, or above
  it (`top`). `match_width` makes the panel as wide as the trigger.

  ## Examples

      <.menu id="account-menu" label="Your account" panel_class="w-56">
        <:trigger>{@current_scope.user.email}</:trigger>
        <.menu_label>Signed in</.menu_label>
        <li><.link href={~p"/users/settings"} class="menu-item">Settings</.link></li>
        <.menu_separator />
        <li><.link href={~p"/users/log-out"} method="delete" class="menu-item">Log out</.link></li>
      </.menu>
  """
  attr :id, :string, required: true, doc: "the panel's id; the trigger's is `<id>-trigger`"
  attr :label, :string, required: true, doc: "the accessible name of the trigger"
  attr :position, :string, default: "end", values: ~w(start end top)
  attr :match_width, :boolean, default: false, doc: "size the panel to the trigger's width"
  attr :class, :any, default: nil
  attr :trigger_class, :any, default: nil
  attr :panel_class, :any, default: nil, doc: "classes added to the panel's, such as a width"
  slot :trigger, required: true
  slot :inner_block, required: true

  def menu(assigns) do
    assigns =
      assign(assigns,
        side: if(assigns.position == "top", do: "top", else: "bottom"),
        align: if(assigns.position == "end", do: "end", else: "start")
      )

    ~H"""
    <div class={["ui-menu", @class]}>
      <button
        id={"#{@id}-trigger"}
        type="button"
        popovertarget={@id}
        aria-haspopup="true"
        aria-label={@label}
        class={["menu-trigger", @trigger_class]}
      >
        {render_slot(@trigger)}
      </button>
      <.popover
        id={@id}
        for={"#{@id}-trigger"}
        side={@side}
        align={@align}
        arrow={false}
        width={if @match_width, do: "trigger"}
        restore_focus
        class={["menu-panel", @panel_class]}
        aria-label={@label}
      >
        <ul id={"#{@id}-items"} class="ui-menu-items" phx-hook=".MenuKeys">
          {render_slot(@inner_block)}
        </ul>
      </.popover>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".MenuKeys">
      // Keyboard movement between a menu's items, focus on opening, and
      // closing the menu once an item is chosen.
      const FOCUSABLE = ".menu-item:not(:disabled)"
      const ACTIONABLE = ".menu-item:not(:disabled):not([aria-disabled='true'])"

      export default {
        mounted() {
          this.panel = this.el.closest("[popover]")
          const items = () => [...this.el.querySelectorAll(FOCUSABLE)]

          this.panel.addEventListener("toggle", (e) => {
            if (e.target !== this.panel || e.newState !== "open") return
            const list = items()
            const first =
              list.find((i) => ["true", "page"].includes(i.getAttribute("aria-current"))) ||
              list[0]
            if (first) first.focus()
          })

          this.el.addEventListener("keydown", (e) => {
            const list = items()
            if (list.length === 0) return
            const at = list.indexOf(document.activeElement)
            let next
            if (e.key === "ArrowDown") next = list[(at + 1) % list.length]
            else if (e.key === "ArrowUp") next = list[(at - 1 + list.length) % list.length]
            else if (e.key === "Home") next = list[0]
            else if (e.key === "End") next = list[list.length - 1]
            else if (e.key.length === 1 && /\S/.test(e.key) && !e.metaKey && !e.ctrlKey) {
              const key = e.key.toLowerCase()
              const rest = [...list.slice(at + 1), ...list.slice(0, at + 1)]
              next = rest.find((i) => i.textContent.trim().toLowerCase().startsWith(key))
            }
            if (next) { e.preventDefault(); next.focus() }
          })

          this.el.addEventListener("click", (e) => {
            if (e.target.closest(ACTIONABLE)) this.panel.hidePopover()
          })
        }
      }
    </script>
    """
  end

  @doc "Heads a group of items in a `menu/1`."
  slot :inner_block, required: true

  def menu_label(assigns) do
    ~H"""
    <li role="presentation" class="ui-menu-label">{render_slot(@inner_block)}</li>
    """
  end

  @doc "Divides groups of items in a `menu/1`."
  def menu_separator(assigns) do
    ~H"""
    <li role="separator" class="ui-menu-separator"></li>
    """
  end

  @doc """
  Renders a popover: a button that opens a small panel of content beside it,
  such as a quick form or details that don't need their own page or dialog.

  It is the browser's own popover (`popover="auto"`), so it needs no server
  round-trip to open or close: it opens from its trigger, closes on Escape,
  a click outside or the trigger again, sits in the top layer (never clipped
  by a scrolling pane or covered by a `z-index`), and the tab order runs from
  the trigger into it. The `.Popover` hook places it on its `side` of the
  trigger, flipping to the other side when there isn't room, and keeps it
  there while the page scrolls or resizes or its content changes. A LiveView
  patch keeps it open.

  The panel's id is `id` and the trigger's `<id>-trigger`. Put `autofocus` on
  a field inside to focus it on opening. To open or close it from a binding,
  use `show_popover/2`, `hide_popover/2` or `toggle_popover/2`, such as
  `phx-click={hide_popover("key-note")}` on a Cancel button; from the server,
  `push_event(socket, "ui:popover", %{id: "key-note", action: "hide"})`, such
  as after a save succeeds (so a form with errors stays open).

  To have the server follow the panel, give `on_open` and/or `on_close`:
  every time the panel actually opens or closes (from its trigger, Escape,
  a click outside, another popover opening or a binding), the hook pushes
  that event with no payload, to the LiveView or LiveComponent holding the
  `target` selector's element (or the panel's own). A nested popover's
  `toggle` and hide command bubble through this panel and are ignored. A
  panel still open when the LiveView reconnects pushes `on_open` again.
  Popovers without them push nothing. Use it to load content only while the
  panel is open.

  Use `menu/1` for a list of navigation links; use this for anything with a
  form or explanation in it.

  ## Examples

      <.popover id="key-note">
        <:trigger size="sm">Add note</:trigger>
        <:title>Key note</:title>
        <:description>Shown to everyone who can see this key.</:description>
        <.form for={@form} phx-submit="save_note">
          <.input field={@form[:note]} type="textarea" label="Note" autofocus />
          <.button variant="primary" size="sm">Save note</.button>
        </.form>
      </.popover>

      <.popover id="run-help" side="right" align="start">
        <:trigger variant="ghost" size="sm" aria-label="About this role">
          <.icon name="hero-information-circle" />
        </:trigger>
        Only members with this role can see the page.
      </.popover>
  """
  attr :id, :string, required: true, doc: "the panel's id; the trigger's is `<id>-trigger`"

  attr :side, :string,
    default: "bottom",
    values: ~w(top right bottom left),
    doc: "the side of the trigger the panel opens on, when there is room"

  attr :align, :string,
    default: "center",
    values: ~w(start center end),
    doc: "the panel's alignment with the trigger along that side"

  attr :class, :any, default: "w-72", doc: "classes added to the panel's, such as a width"

  attr :width, :string,
    default: nil,
    values: [nil, "trigger"],
    doc: "`\"trigger\"` sizes the panel to the trigger's width, as a field's dropdown"

  attr :arrow, :boolean,
    default: true,
    doc: "whether an arrow points from the panel at the trigger"

  attr :for, :string,
    default: nil,
    doc:
      "the id of a control elsewhere the panel opens beside, in place of its own trigger: " <>
        "one panel shared by many controls, opened with a `\"ui:popover\"` push event"

  attr :on_open, :string,
    default: nil,
    doc: "an event pushed (no payload) each time the panel opens; nil pushes nothing"

  attr :on_close, :string,
    default: nil,
    doc: "an event pushed (no payload) each time the panel closes; nil pushes nothing"

  attr :show_on_mount, :boolean,
    default: false,
    doc:
      "open the panel as soon as it is added, for a panel the server renders only " <>
        "while it should be open"

  attr :restore_focus, :boolean,
    default: false,
    doc:
      "when the panel closes and focus is inside it or lost to the page, focus " <>
        "returns to its trigger. A click that already moved focus elsewhere keeps it"

  attr :target, :string,
    default: nil,
    doc:
      "a query selector of an element in the LiveView or LiveComponent that receives " <>
        "`on_open` and `on_close`; default the panel's own"

  attr :role, :any,
    default: "dialog",
    doc: "the panel's role; a panel that holds only a list, such as a combobox's, sets its own"

  attr :inline, :boolean,
    default: false,
    doc:
      "render phrasing-only `<span>` elements so the popover can sit inside a `<p>` without closing it"

  attr :rest, :global, doc: "attributes added to the panel"

  slot :trigger, doc: "the trigger button's label (required without `for`)" do
    attr :variant, :string, doc: "a `button/1` variant; default `outline`"
    attr :size, :string, doc: "a `button/1` size"
    attr :icon, :string, doc: "a `button/1` leading icon"
    attr :class, :any, doc: "classes added to the button's, for layout only"
    attr :disabled, :boolean

    attr :refused, :string,
      doc:
        "why the panel can't open right now: the trigger stays focusable but reads as " <>
          "disabled, is described by the reason, and opens nothing"

    attr :title, :string, doc: "the button's tooltip"
    attr :"aria-label", :string
    attr :describedby, :string, doc: "the id of text that further describes the trigger"
  end

  slot :title, doc: "the panel's heading, which also names it"
  slot :description, doc: "a muted line under the title"
  slot :inner_block

  def popover(assigns) do
    trigger = List.first(assigns.trigger)
    refused = trigger && trigger[:refused]

    assigns =
      assign(assigns,
        trigger: trigger,
        refused: refused,
        panel_tag: if(assigns.inline, do: "span", else: "div"),
        heading_tag: if(assigns.inline, do: "span", else: "div"),
        text_tag: if(assigns.inline, do: "span", else: "p"),
        trigger_attrs:
          trigger &&
            assigns_to_attributes(trigger, [
              :variant,
              :size,
              :icon,
              :class,
              :refused,
              :describedby
            ]),
        trigger_describedby:
          [refused && "#{assigns.id}-refused", trigger && trigger[:describedby]]
          |> Enum.filter(& &1)
          |> Enum.join(" ")
      )

    ~H"""
    <.button
      :if={@for == nil}
      id={"#{@id}-trigger"}
      type="button"
      popovertarget={!@refused && @id}
      aria-haspopup="dialog"
      aria-disabled={@refused && "true"}
      aria-describedby={@trigger_describedby != "" && @trigger_describedby}
      variant={@trigger[:variant] || "outline"}
      size={@trigger[:size] || "md"}
      icon={@trigger[:icon]}
      class={@trigger[:class]}
      {@trigger_attrs}
    >
      {render_slot(@trigger)}
    </.button>
    <span :if={@for == nil && @refused} id={"#{@id}-refused"} class="sr-only">{@refused}</span>
    <.dynamic_tag
      tag_name={@panel_tag}
      id={@id}
      popover="auto"
      role={@role}
      aria-labelledby={@title != [] && "#{@id}-title"}
      aria-describedby={@description != [] && "#{@id}-description"}
      phx-hook=".Popover"
      phx-mounted={JS.ignore_attributes(["style", "data-placement"])}
      data-trigger={@for || "#{@id}-trigger"}
      data-side={@side}
      data-align={@align}
      data-width={@width}
      data-on-open={@on_open}
      data-on-close={@on_close}
      data-show-on-mount={@show_on_mount && "true"}
      data-restore-focus={@restore_focus && "true"}
      data-event-target={@target}
      class={["popover-panel", @class]}
      {@rest}
    >
      <span
        :if={@arrow}
        id={"#{@id}-arrow"}
        class="popover-arrow"
        aria-hidden="true"
        phx-mounted={JS.ignore_attributes("style")}
      />
      <.dynamic_tag
        :if={@title != [] || @description != []}
        tag_name={@heading_tag}
        class="popover-heading"
      >
        <.dynamic_tag
          :if={@title != []}
          tag_name={@text_tag}
          id={"#{@id}-title"}
          class="popover-title"
        >
          {render_slot(@title)}
        </.dynamic_tag>
        <.dynamic_tag
          :if={@description != []}
          tag_name={@text_tag}
          id={"#{@id}-description"}
          class="popover-description"
        >
          {render_slot(@description)}
        </.dynamic_tag>
      </.dynamic_tag>
      {render_slot(@inner_block)}
    </.dynamic_tag>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Popover">
      // Places a native popover beside its trigger and reports opens and
      // closes to the server when asked. Events from a nested popover are
      // ignored, so closing one inside cannot close or report its parent.
      const GAP = 8
      const MARGIN = 8
      const ARROW = 10
      const ARROW_INSET = 12
      const OPPOSITE = {top: "bottom", bottom: "top", left: "right", right: "left"}

      export default {
        mounted() {
          this.place = () => this.position()
          this.resizeObserver = new ResizeObserver(this.place)
          // The browser closes the popover on Escape; a window-level binding (a dialog's) must not also run.
          this.onEscape = (e) => {
            if (e.key === "Escape" && this.el.matches(":popover-open")) e.stopPropagation()
          }

          this.el.addEventListener("beforetoggle", (e) => {
            if (e.target !== this.el) return
            if (e.newState === "open") requestAnimationFrame(this.place)
          })
          this.el.addEventListener("toggle", (e) => {
            if (e.target !== this.el) return
            if (e.newState === "open") { this.position(); this.follow() }
            else { this.unfollow(); this.restoreFocus() }
            this.report(e.newState)
          })
          this.el.addEventListener("ui:popover", (e) => {
            if (e.target !== this.el) return
            this.act(e.detail.action)
          })
          this.handleEvent("ui:popover", ({id, action}) => {
            if (id === this.el.id) this.act(action)
          })

          if (this.el.dataset.showOnMount === "true") this.act("show")
          else this.reportIfOpen()
        },

        // Reconnects remount the server while the browser may keep the popover open.
        reconnected() { this.reportIfOpen() },

        destroyed() { this.unfollow() },

        reportIfOpen() {
          if (this.el.matches(":popover-open")) this.report("open")
        },

        report(state) {
          const {onOpen, onClose, eventTarget} = this.el.dataset
          const event = state === "open" ? onOpen : onClose
          if (!event) return
          this.pushEventTo(eventTarget || this.el, event, {})
        },

        // Restore lost focus without overriding a deliberate click on another control.
        restoreFocus() {
          if (this.el.dataset.restoreFocus !== "true") return
          const active = document.activeElement
          if (active && active !== document.body && !this.el.contains(active)) return
          const trigger = document.getElementById(this.el.dataset.trigger)
          if (trigger) trigger.focus()
        },

        act(action) {
          if (action === "show") this.el.showPopover()
          else if (action === "hide") this.el.hidePopover()
          else this.el.togglePopover()
        },

        follow() {
          window.addEventListener("scroll", this.place, {capture: true, passive: true})
          window.addEventListener("resize", this.place, {passive: true})
          document.addEventListener("keydown", this.onEscape)
          this.resizeObserver.observe(this.el)
          const trigger = document.getElementById(this.el.dataset.trigger)
          if (trigger) this.resizeObserver.observe(trigger)
        },

        unfollow() {
          window.removeEventListener("scroll", this.place, {capture: true})
          window.removeEventListener("resize", this.place)
          document.removeEventListener("keydown", this.onEscape)
          this.resizeObserver.disconnect()
        },

        position() {
          const trigger = document.getElementById(this.el.dataset.trigger)
          if (!trigger || !this.el.matches(":popover-open")) return

          const t = trigger.getBoundingClientRect()
          if (this.el.dataset.width === "trigger") this.el.style.width = `${Math.round(t.width)}px`
          const p = this.el.getBoundingClientRect()
          const vw = document.documentElement.clientWidth
          const vh = document.documentElement.clientHeight
          const room = {top: t.top, bottom: vh - t.bottom, left: t.left, right: vw - t.right}
          const needed = (side) => (side === "top" || side === "bottom" ? p.height : p.width) + GAP + MARGIN

          const {side: preferred, align} = this.el.dataset
          let side = preferred
          if (room[side] < needed(side) && room[OPPOSITE[side]] > room[side]) side = OPPOSITE[side]

          const vertical = side === "top" || side === "bottom"
          const along = (start, size, panel) =>
            align === "start" ? start : align === "end" ? start + size - panel : start + (size - panel) / 2
          const clamp = (value, size, max) => Math.min(Math.max(value, MARGIN), Math.max(MARGIN, max - size - MARGIN))

          const top = vertical
            ? (side === "bottom" ? t.bottom + GAP : t.top - GAP - p.height)
            : along(t.top, t.height, p.height)
          const left = vertical
            ? along(t.left, t.width, p.width)
            : (side === "right" ? t.right + GAP : t.left - GAP - p.width)

          const placedTop = Math.round(clamp(top, p.height, vh))
          const placedLeft = Math.round(clamp(left, p.width, vw))
          this.el.style.top = `${placedTop}px`
          this.el.style.left = `${placedLeft}px`
          this.el.dataset.placement = side

          const arrow = document.getElementById(`${this.el.id}-arrow`)
          if (!arrow) return
          const pointAt = (middle, start, size) =>
            Math.round(Math.min(Math.max(middle - start - ARROW / 2, ARROW_INSET), size - ARROW_INSET - ARROW))
          // Arrow offsets start inside the border, at clientLeft and clientTop.
          arrow.style.left = vertical
            ? `${pointAt(t.left + t.width / 2, placedLeft + this.el.clientLeft, p.width)}px`
            : ""
          arrow.style.top = vertical
            ? ""
            : `${pointAt(t.top + t.height / 2, placedTop + this.el.clientTop, p.height)}px`
        },
      }
    </script>
    """
  end

  @doc """
  Renders a split button: a small bordered main action joined to a "…"
  button that opens a `popover/1` menu of related actions. The main
  button's id is `id` and gets the `rest` attributes; the menu's id is
  `<id>-menu` and its trigger's `<id>-menu-trigger`. Give the menu's
  buttons the `menu-item` class and close the menu from them with
  `hide_popover/2`.

  ## Examples

      <.split_button id="approve" phx-click="approve" menu_label="More ways to approve">
        Approve
        <:menu>
          <button type="button" class="menu-item" phx-click={hide_popover("approve-menu")}>
            Approve with note…
          </button>
        </:menu>
      </.split_button>
  """
  attr :id, :string, required: true
  attr :menu_label, :string, required: true, doc: "the accessible name of the \"…\" button"
  attr :rest, :global, include: ~w(disabled), doc: "attributes added to the main button"
  slot :inner_block, required: true
  slot :menu, required: true

  def split_button(assigns) do
    ~H"""
    <.button_group class="ui-split-button">
      <.button id={@id} type="button" variant="outline" size="sm" {@rest}>
        {render_slot(@inner_block)}
      </.button>
      <.popover id={"#{@id}-menu"} align="end" arrow={false} class="ui-split-menu">
        <:trigger variant="outline" size="sm" aria-label={@menu_label} title={@menu_label}>
          <.icon name="hero-ellipsis-horizontal" class="size-4" />
        </:trigger>
        {render_slot(@menu)}
      </.popover>
    </.button_group>
    """
  end

  @doc """
  Joins related buttons into one control with shared borders and corners,
  such as a pager, a set of view modes or a count with its actions.

  Put `button/1`s, `button_group_text/1` and popover or menu triggers in it.
  `outline` buttons read best joined; `soft` and `ghost` work too. Give the
  group a `label` naming what its buttons act on. The buttons stay separate
  tab stops. For one main action with a menu of variants, use
  `split_button/1`, which is built on this.

  ## Examples

      <.button_group label="Pages">
        <.button variant="outline" size="sm" aria-label="Previous page">
          <.icon name="hero-chevron-left-mini" class="size-4" />
        </.button>
        <.button_group_text>Page 2 of 9</.button_group_text>
        <.button variant="outline" size="sm" aria-label="Next page">
          <.icon name="hero-chevron-right-mini" class="size-4" />
        </.button>
      </.button_group>
  """
  attr :label, :string, default: nil, doc: "the group's accessible name"
  attr :orientation, :string, default: "horizontal", values: ~w(horizontal vertical)
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def button_group(assigns) do
    ~H"""
    <div
      role="group"
      aria-label={@label}
      class={["ui-button-group", "ui-button-group-#{@orientation}", @class]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc """
  Shows text joined to the buttons of a `button_group/1`, such as a count,
  a page number or a unit.
  """
  attr :rest, :global
  slot :inner_block, required: true

  def button_group_text(assigns) do
    ~H"""
    <span class="ui-button-group-text" {@rest}>{render_slot(@inner_block)}</span>
    """
  end

  @doc "Opens the `popover/1` with the given id."
  def show_popover(js \\ %JS{}, id), do: popover_action(js, id, "show")

  @doc "Closes the `popover/1` with the given id."
  def hide_popover(js \\ %JS{}, id), do: popover_action(js, id, "hide")

  @doc "Opens the `popover/1` with the given id, or closes it if it is open."
  def toggle_popover(js \\ %JS{}, id), do: popover_action(js, id, "toggle")

  defp popover_action(js, id, action),
    do: JS.dispatch(js, "ui:popover", to: "##{id}", detail: %{action: action})
end
