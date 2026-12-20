defmodule GoodBaseWeb.Components.Conversation do
  @moduledoc """
  The conversation pattern: messages exchanged between people, or between a
  person and an assistant. `message/1` lays out one row (avatar, name, time,
  footer), `bubble/1` is the framed text inside it, `reasoning_block/1` folds
  an assistant's thinking trace, `message_actions/1` renders a message's
  footer toolbar, `citation/1` and `citation_list/1` reference sources,
  `approval_card/1` and `secret_card/1` pause a thread for human input, and
  `composer/1` is the auto-growing message input with optional inline
  attachment previews.

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. Components here take generic attributes and
  slots and know nothing about any feature; a page maps its records to them.
  """
  use Phoenix.Component
  use Gettext, backend: GoodBaseWeb.Gettext

  import GoodBaseWeb.Components.Actions,
    only: [button: 1, copy_button: 1, popover: 1, text_link: 1]

  import GoodBaseWeb.Components.Data, only: [avatar: 1]
  import GoodBaseWeb.Components.Forms, only: [choice_group: 1, input: 1]
  import GoodBaseWeb.Components.Status, only: [spinner: 1, status_badge: 1]
  import GoodBaseWeb.CoreComponents, only: [icon: 1]

  alias Phoenix.LiveView.JS

  @doc """
  Renders a message bubble: framed conversational text.

  Variants:

    * `primary` - the current person's own messages
    * `neutral` - the default, for other people's messages
    * `outline` - quoted or rich content
    * `ghost` - unframed, full-width content such as an assistant's answer
    * `error` - a message that failed; say so in the text too

  A bubble is as wide as its text, up to 80% of the row (`ghost` takes the
  whole row). Pass `streaming` while assistant tokens are still arriving to
  mark the bubble `aria-busy="true"` and show a terminal block cursor (held
  steady under reduced motion). Pass `prose` for readable rhythm on
  multi-block assistant answers with lists, headings, and inline code.

  `:reactions` overlaps the bubble's lower edge; give it an `aria-label` that
  reads the reactions as one phrase, since it is announced as one image.

  ## Examples

      <.bubble variant="primary" align="end">Can you share the exact error?</.bubble>

      <.bubble variant="ghost" prose streaming={@streaming?}>
        <p>Pin <code>algorithms: ["HS256"]</code> before verifying the token.</p>
      </.bubble>
  """
  attr :variant, :string, default: "neutral", values: ~w(primary neutral outline ghost error)
  attr :align, :string, default: "start", values: ~w(start end)
  attr :streaming, :boolean, default: false, doc: "shows a terminal cursor while tokens arrive"

  attr :prose, :boolean,
    default: false,
    doc: "applies readable rhythm to multi-block assistant copy"

  attr :class, :any, default: nil
  attr :rest, :global

  slot :reactions do
    attr :"aria-label", :string, required: true
  end

  slot :inner_block, required: true

  def bubble(assigns) do
    ~H"""
    <div
      class={["ui-bubble", "ui-bubble-#{@variant}", "ui-bubble-#{@align}", @class]}
      aria-busy={@streaming && "true"}
      {@rest}
    >
      <div class={[
        "ui-bubble-content",
        @prose && "ui-prose",
        @streaming && "ui-bubble-streaming"
      ]}>
        {render_slot(@inner_block)}
      </div>
      <div
        :for={reactions <- @reactions}
        role="img"
        aria-label={reactions[:"aria-label"]}
        class="ui-bubble-reactions"
      >
        {render_slot(reactions)}
      </div>
    </div>
    """
  end

  @doc """
  Stacks consecutive `bubble/1`s from one sender closer together.
  """
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def bubble_group(assigns) do
    ~H"""
    <div class={["ui-bubble-group", @class]}>{render_slot(@inner_block)}</div>
    """
  end

  @doc """
  Renders one message in a conversation: an avatar, a header with the
  sender and time, the message surface (usually a `bubble/1`) and a footer
  for status and actions.

  `align="end"` puts the row on the right, for the current person's own
  messages. `avatar` is the sender's name, shown as an `avatar/1` (with
  `avatar_src` for an image); leave it nil for no avatar, or set
  `avatar=""` on the earlier messages of a `message_group/1` to keep them
  aligned with the last one. Name
  icon-only footer actions after what they act on.

  ## Examples

      <.message avatar="Grace Hopper">
        <:header>Grace Hopper <time>2026-12-09 14:02 UTC</time></:header>
        <.bubble>The build failed while installing dependencies.</.bubble>
        <:footer>Read</:footer>
      </.message>
  """
  attr :align, :string, default: "start", values: ~w(start end)

  attr :avatar, :string,
    default: nil,
    doc: "the sender's name; \"\" keeps the avatar's space empty"

  attr :avatar_src, :string, default: nil, doc: "the sender's image"
  attr :class, :any, default: nil
  attr :rest, :global
  slot :header
  slot :footer
  slot :inner_block, required: true

  def message(assigns) do
    ~H"""
    <div class={["ui-message", "ui-message-#{@align}", @class]} {@rest}>
      <div :if={@avatar} aria-hidden="true" class="ui-message-avatar">
        <.avatar :if={@avatar != ""} name={@avatar} src={@avatar_src} />
      </div>
      <div class="ui-message-content">
        <div :if={@header != []} class="ui-message-header">{render_slot(@header)}</div>
        {render_slot(@inner_block)}
        <div :if={@footer != []} class="ui-message-footer">{render_slot(@footer)}</div>
      </div>
    </div>
    """
  end

  @doc """
  Stacks consecutive `message/1`s from one sender closer together.
  """
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def message_group(assigns) do
    ~H"""
    <div class={["ui-message-group", @class]}>{render_slot(@inner_block)}</div>
    """
  end

  @doc """
  Renders an inset conversation composer: a single bordered field containing
  optional attachment thumbnails at the top, an auto-growing borderless
  textarea in the middle, and an action bar (attach trigger, keyboard hint,
  and square primary send button) along the bottom.

  The colocated `.Composer` hook grows the textarea up to ~6 lines (`150px`),
  submits the enclosing form on `Enter` (while `Shift+Enter` inserts a newline
  and IME composition is ignored), keeps the send button disabled when both
  text and attachments are empty, and resets height after a send.

  Pass `upload` (a `Phoenix.LiveView.UploadConfig`) to enable inline
  attachment previews with `on_cancel_upload`, or supply custom previews and
  controls with the `:attachments` and `:tools` slots.

  ## Examples

      <.composer
        id="chat-composer"
        field={@message_form[:body]}
        upload={@uploads.screenshots}
        on_cancel_upload="cancel_screenshot"
      />
  """
  attr :id, :string, required: true
  attr :field, Phoenix.HTML.FormField, default: nil
  attr :input_id, :string, default: nil
  attr :name, :string, default: nil
  attr :value, :string, default: nil
  attr :label, :string, default: "Message"
  attr :placeholder, :string, default: "Write a message…"
  attr :hint, :string, default: "Enter to send"
  attr :send_id, :string, default: nil
  attr :send_label, :string, default: "Send message"
  attr :send_disabled, :boolean, default: nil
  attr :disable_with, :string, default: nil
  attr :streaming, :boolean, default: false, doc: "swaps Send for Stop and blocks Enter submit"
  attr :on_stop, :any, default: nil, doc: "event name or JS command fired by Stop while streaming"
  attr :stop_label, :string, default: "Stop generating"
  attr :stop_target, :any, default: nil
  attr :upload, :any, default: nil
  attr :attach_id, :string, default: nil
  attr :attach_icon, :string, default: "hero-photo-mini"
  attr :attach_label, :string, default: "Attach a screenshot"
  attr :on_cancel_upload, :string, default: nil
  attr :upload_target, :any, default: nil
  attr :has_attachments, :boolean, default: false
  attr :class, :any, default: nil

  slot :attachments
  slot :tools

  def composer(assigns) do
    assigns = assign_composer_state(assigns)

    ~H"""
    <div class={["ui-composer-wrap", @class]}>
      <div
        id={@id}
        phx-hook=".Composer"
        phx-drop-target={@upload && @upload.ref}
        data-has-attachments={to_string(@has_any_attachments?)}
        data-streaming={to_string(@streaming)}
        data-send-disabled={is_boolean(@send_disabled) && to_string(@send_disabled)}
        class="ui-composer"
      >
        <.live_file_input :if={@upload} upload={@upload} class="sr-only" />

        <div :if={@has_any_attachments?} class="ui-composer-attachments">
          <div
            :for={entry <- @upload_entries}
            id={"#{@id}-entry-#{entry.ref}"}
            class="ui-composer-attachment"
          >
            <span
              :if={image_upload_entry?(entry)}
              class="ui-composer-thumb"
              title={entry.client_name}
            >
              <.live_img_preview entry={entry} alt={entry.client_name} />
            </span>
            <span
              :if={!image_upload_entry?(entry)}
              class="ui-composer-file"
              title={entry.client_name}
            >
              <.icon name="hero-document-mini" class="size-4 shrink-0 text-muted" />
              <span class="ui-composer-file-name">{entry.client_name}</span>
            </span>
            <button
              :if={@on_cancel_upload}
              type="button"
              class="ui-composer-remove"
              phx-click={@on_cancel_upload}
              phx-value-ref={entry.ref}
              phx-value-name={@upload.name}
              phx-target={@upload_target}
              aria-label={gettext("Remove %{name}", name: entry.client_name)}
            >
              <.icon name="hero-x-mark-mini" class="size-3.5" />
            </button>
          </div>
          {render_slot(@attachments)}
        </div>

        <textarea
          id={@resolved_input_id}
          name={@resolved_name}
          rows="1"
          aria-label={@label}
          placeholder={@placeholder}
          autocomplete="off"
          data-composer-input
          class="ui-composer-input"
        >{Phoenix.HTML.Form.normalize_value("textarea", @resolved_value)}</textarea>

        <div class="ui-composer-bar">
          <.button
            :if={@upload}
            id={@attach_id}
            type="button"
            variant="ghost"
            size="sm"
            class="ui-composer-attach"
            data-composer-attach
            aria-label={@attach_label}
            aria-pressed={to_string(@upload_entries != [])}
            icon={@attach_icon}
          >
            <span class="sr-only">{@attach_label}</span>
          </.button>
          {render_slot(@tools)}
          <span :if={@hint} class="ui-composer-hint">{@hint}</span>
          <.button
            :if={!@streaming}
            id={@send_id}
            type="submit"
            variant="primary"
            size="sm"
            class="ui-composer-send"
            data-composer-send
            aria-label={@send_label}
            disabled={@resolved_send_disabled?}
            phx-disable-with={@disable_with}
            icon="hero-arrow-up-mini"
          >
            <span class="sr-only">{@send_label}</span>
          </.button>
          <.button
            :if={@streaming}
            id={@send_id || "#{@id}-stop"}
            type="button"
            variant="outline"
            size="sm"
            class="ui-composer-send ui-composer-stop"
            data-composer-stop
            disabled={is_nil(@on_stop)}
            phx-click={@on_stop}
            phx-target={@stop_target}
            aria-label={@stop_label}
            icon="hero-stop-mini"
          >
            <span class="sr-only">{@stop_label}</span>
          </.button>
        </div>
      </div>

      <p :for={err <- @upload_error_messages} class="ui-field-error">
        <.icon name="hero-exclamation-circle-mini" class="size-4 shrink-0" />
        {err}
      </p>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".Composer">
        export default {
          mounted() {
            this._refocusOnSwap = false
            this._lastInputId = this.currentInput()?.id || null

            this._onInput = (e) => {
              if (!e.target.matches("[data-composer-input]")) return
              this.sync()
            }

            this._onKeydown = (e) => {
              if (!e.target.matches("[data-composer-input]")) return
              if (e.key !== "Enter" || e.shiftKey || e.isComposing || e.keyCode === 229) return
              e.preventDefault()
              if (this.el.dataset.streaming === "true" || !this.canSend()) return
              this._refocusOnSwap = true
              const form = this.el.closest("form")
              if (form) form.requestSubmit()
            }

            this._onClick = (e) => {
              if (!e.target.closest("[data-composer-attach]")) return
              const input = this.el.querySelector('input[type="file"]')
              if (input) input.click()
            }

            this._onPaste = (e) => {
              const fileInput = this.el.querySelector('input[type="file"]')
              if (!fileInput || fileInput.disabled) return
              const data = e.clipboardData
              if (!data) return

              const pasted = []
              if (data.files && data.files.length > 0) {
                for (const file of data.files) pasted.push(file)
              } else if (data.items) {
                for (const item of data.items) {
                  if (item.kind === "file") {
                    const file = item.getAsFile()
                    if (file) pasted.push(file)
                  }
                }
              }

              if (pasted.length === 0) return

              e.preventDefault()
              const dt = new DataTransfer()
              for (const file of pasted) {
                dt.items.add(this.normalizePastedFile(file))
              }
              fileInput.files = dt.files
              fileInput.dispatchEvent(new Event("input", { bubbles: true }))
            }

            this.el.addEventListener("input", this._onInput)
            this.el.addEventListener("keydown", this._onKeydown)
            this.el.addEventListener("click", this._onClick)
            this.el.addEventListener("paste", this._onPaste)
            this.sync()
          },

          updated() {
            const input = this.currentInput()
            const nextId = input ? input.id : null
            if (this._refocusOnSwap && input && nextId !== this._lastInputId) {
              input.focus()
              this._refocusOnSwap = false
            }
            this._lastInputId = nextId
            this.sync()
          },

          destroyed() {
            this.el.removeEventListener("input", this._onInput)
            this.el.removeEventListener("keydown", this._onKeydown)
            this.el.removeEventListener("click", this._onClick)
            this.el.removeEventListener("paste", this._onPaste)
          },

          normalizePastedFile(file) {
            if (file.name && file.name.trim() !== "") return file
            const rawExt = file.type && file.type.includes("/") ? file.type.split("/")[1] : "png"
            const ext = rawExt.replace(/[^a-z0-9]/gi, "") || "png"
            return new File([file], `pasted-${Date.now()}.${ext}`, {
              type: file.type || "application/octet-stream"
            })
          },

          currentInput() {
            return this.el.querySelector("[data-composer-input]")
          },

          canSend() {
            if (this.el.dataset.sendDisabled === "true") return false
            if (this.el.dataset.sendDisabled === "false") return true
            const input = this.currentInput()
            const hasText = input ? input.value.trim() !== "" : false
            const hasAttachments = this.el.dataset.hasAttachments === "true"
            return hasText || hasAttachments
          },

          sync() {
            const input = this.currentInput()
            if (input) {
              input.style.height = "auto"
              input.style.height = `${input.scrollHeight}px`
            }
            const send = this.el.querySelector("[data-composer-send]")
            if (send) {
              send.disabled = !this.canSend()
            }
          }
        }
      </script>
    </div>
    """
  end

  defp assign_composer_state(assigns) do
    upload_entries = if assigns.upload, do: assigns.upload.entries, else: []
    value = field_attr(assigns.value, assigns.field, :value, "")

    has_any_attachments? =
      assigns.has_attachments or upload_entries != [] or assigns.attachments != []

    assign(assigns,
      resolved_input_id: field_attr(assigns.input_id, assigns.field, :id, "#{assigns.id}-input"),
      resolved_name: field_attr(assigns.name, assigns.field, :name, nil),
      resolved_value: value,
      upload_entries: upload_entries,
      has_any_attachments?: has_any_attachments?,
      resolved_send_disabled?:
        composer_send_disabled?(assigns.send_disabled, value, has_any_attachments?),
      upload_error_messages: collect_upload_errors(assigns.upload, upload_entries)
    )
  end

  @image_extensions ~w(.png .jpg .jpeg .webp .gif .avif)

  defp image_upload_entry?(%{client_type: type}) when is_binary(type) and type != "" do
    String.starts_with?(String.downcase(type), "image/") and
      not String.contains?(String.downcase(type), "svg")
  end

  defp image_upload_entry?(%{client_name: name}) when is_binary(name) do
    String.downcase(Path.extname(name)) in @image_extensions
  end

  defp image_upload_entry?(_entry), do: false

  defp field_attr(nil, %Phoenix.HTML.FormField{} = field, key, default),
    do: Map.get(field, key) || default

  defp field_attr(nil, _field, _key, default), do: default
  defp field_attr(explicit, _field, _key, _default), do: explicit

  defp composer_send_disabled?(disabled, _value, _has_attachments?) when is_boolean(disabled),
    do: disabled

  defp composer_send_disabled?(nil, value, has_attachments?),
    do: String.trim(to_string(value)) == "" and not has_attachments?

  defp collect_upload_errors(nil, _entries), do: []

  defp collect_upload_errors(upload, entries) do
    (upload_errors(upload) ++ Enum.flat_map(entries, &upload_errors(upload, &1)))
    |> Enum.uniq()
    |> Enum.map(&composer_upload_error/1)
  end

  defp composer_upload_error(:too_large), do: gettext("The file is too large.")
  defp composer_upload_error(:not_accepted), do: gettext("This type of file is not accepted.")

  defp composer_upload_error(:too_many_files),
    do: gettext("Too many files. Remove one to continue.")

  defp composer_upload_error(:external_client_failure),
    do: gettext("The upload failed. Try again.")

  defp composer_upload_error(:storage_disabled),
    do: gettext("File uploads are currently disabled.")

  defp composer_upload_error(:unauthorized),
    do: gettext("You do not have permission to upload files.")

  defp composer_upload_error(:invalid_filename), do: gettext("This filename is not allowed.")

  defp composer_upload_error(%{__struct__: Waffle.LiveView.Error, message: message})
       when is_binary(message),
       do: message

  defp composer_upload_error(other),
    do: gettext("The upload failed (%{reason}).", reason: inspect(other))

  @doc """
  Renders an assistant's thinking state or collapsible reasoning trace.

  When given an inner block, renders a bordered native `<details>` panel that
  preserves its open/closed state across LiveView patches via
  `JS.ignore_attributes("open")`. When called without an inner block, renders
  a compact inline status line (for minimal "Thinking…" states before any
  reasoning text arrives).

  ## Examples

      <.reasoning_block id="turn-1-thinking" state="thinking" />

      <.reasoning_block id="turn-2-reasoning" duration="5s">
        Checking `jwt.verify` in the auth middleware for an algorithms allowlist.
      </.reasoning_block>
  """
  attr :id, :string, required: true
  attr :state, :string, default: "done", values: ~w(thinking done)
  attr :label, :string, default: nil, doc: "summary label; defaults from `state` and `duration`"
  attr :duration, :string, default: nil, doc: "formatted elapsed time such as \"5s\""

  attr :open, :boolean,
    default: false,
    doc: "initial open state; preserved across LiveView patches"

  attr :class, :any, default: nil
  attr :rest, :global

  slot :inner_block, doc: "optional reasoning text; omit for an inline status line"

  def reasoning_block(assigns) do
    assigns = assign(assigns, :summary_label, reasoning_label(assigns))

    ~H"""
    <div
      :if={@inner_block == []}
      id={@id}
      role="status"
      class={["ui-reasoning-inline", @class]}
      {@rest}
    >
      <.spinner :if={@state == "thinking"} class="size-3.5" />
      <span class="ui-reasoning-label">{@summary_label}</span>
    </div>
    <details
      :if={@inner_block != []}
      id={@id}
      open={@open}
      phx-mounted={JS.ignore_attributes("open")}
      class={["ui-reasoning", @state == "thinking" && "ui-reasoning-active", @class]}
      {@rest}
    >
      <summary class="ui-reasoning-summary">
        <.spinner :if={@state == "thinking"} class="size-3.5" />
        <.icon
          :if={@state == "done"}
          name="hero-chevron-right-micro"
          class="ui-reasoning-chevron size-3.5"
        />
        <span class="ui-reasoning-label">{@summary_label}</span>
      </summary>
      <div class="ui-reasoning-body" tabindex="0" role="region" aria-label={@summary_label}>
        {render_slot(@inner_block)}
      </div>
    </details>
    """
  end

  defp reasoning_label(%{label: label}) when is_binary(label) and label != "", do: label
  defp reasoning_label(%{state: "thinking"}), do: gettext("Thinking…")

  defp reasoning_label(%{duration: duration}) when is_binary(duration) and duration != "",
    do: gettext("Thought for %{duration}", duration: duration)

  defp reasoning_label(_assigns), do: gettext("Thought")

  @doc """
  Renders a standardized toolbar under a message (usually inside
  `message/1`'s `:footer` slot) with an optional `copy_button/1`, quiet icon
  actions (feedback, retry, reply), and an optional `:more` overflow slot.

  Every `:action` requires an accessible `label`. Set `pressed` to a boolean
  on toggle actions such as thumbs up / thumbs down so `aria-pressed` and the
  active primary tint stay in sync.

  ## Examples

      <.message_actions id="msg-1-actions" copy_value={@msg.body}>
        <:action
          icon="hero-hand-thumb-up-mini"
          label="Mark response helpful"
          pressed={@msg.rating == :up}
          phx-click="rate_message"
          phx-value-id={@msg.id}
        />
      </.message_actions>
  """
  attr :id, :string, required: true
  attr :copy_value, :string, default: nil, doc: "when set, renders a leading copy_button/1"
  attr :copy_label, :string, default: "Copy message"
  attr :label, :string, default: "Message actions", doc: "accessible name for the toolbar"
  attr :class, :any, default: nil
  attr :rest, :global

  slot :action, doc: "icon buttons rendered in the toolbar" do
    attr :id, :string
    attr :icon, :string, required: true
    attr :label, :string, required: true
    attr :pressed, :boolean
    attr :disabled, :boolean
    attr :on_click, :any
    attr :"phx-click", :any
    attr :"phx-target", :any
    attr :"phx-value-id", :string

    attr :values, :map,
      doc: "extra `phx-value-*` attributes (unprefixed keys are automatically prefixed)"
  end

  slot :more, doc: "optional trailing controls such as a `<.menu>`"

  def message_actions(assigns) do
    ~H"""
    <div id={@id} role="toolbar" aria-label={@label} class={["ui-message-actions", @class]} {@rest}>
      <.copy_button
        :if={@copy_value}
        id={"#{@id}-copy"}
        value={@copy_value}
        label={@copy_label}
        class="ui-message-action"
      />
      <.button
        :for={action <- @action}
        id={action[:id]}
        type="button"
        variant="ghost"
        size="sm"
        icon={action.icon}
        aria-label={action.label}
        title={action.label}
        aria-pressed={if(is_boolean(action[:pressed]), do: to_string(action[:pressed]))}
        disabled={action[:disabled]}
        phx-click={action[:on_click] || action[:"phx-click"]}
        phx-target={action[:"phx-target"]}
        phx-value-id={action[:"phx-value-id"]}
        class="ui-message-action"
        {action_values(action[:values])}
      >
        <span class="sr-only">{action.label}</span>
      </.button>
      {render_slot(@more)}
    </div>
    """
  end

  defp action_values(nil), do: %{}

  defp action_values(values) when is_map(values) do
    Map.new(values, fn {key, value} ->
      name = to_string(key)

      if String.starts_with?(name, "phx-value-") do
        {name, value}
      else
        {"phx-value-#{name}", value}
      end
    end)
  end

  @doc """
  Renders a compact superscript monospace citation marker, such as `[1]`.

  Supports three modes:

    * With a `:preview` slot (requires `id`) — renders a button that opens an
      inline phrasing-only `Actions.popover/1` previewing the source, with an
      optional link when `href` is also set.
    * With a safe `href` and no `:preview` — renders a direct link.
    * With neither (or a disallowed/empty `href`) — renders a static reference
      marker.

  Only `http://`, `https://`, `mailto:`, `#` fragment, and single-slash `/`
  relative URLs are rendered as links; other schemes degrade safely to
  non-link markup.

  ## Examples

      Pin the algorithm to HS256 <.citation index={1} label="Source 1: auth.ex" href="#src-1" />.

      <.citation id="cite-1" index={1} label="Source 1: RFC 8725" href="https://example.com">
        <:preview title="RFC 8725 §3.1">Always restrict accepted JWT algorithms.</:preview>
      </.citation>
  """
  attr :id, :string, default: nil, doc: "required when `:preview` is supplied"
  attr :index, :any, required: true, doc: "number or short key shown inside the marker"
  attr :label, :string, required: true, doc: "accessible name naming the source"
  attr :href, :string, default: nil, doc: "source URL"
  attr :target, :string, default: nil, doc: "link target such as `_blank`"

  attr :rel, :string,
    default: nil,
    doc: "link rel; defaults to `noopener noreferrer` for `_blank`"

  attr :class, :any, default: nil
  attr :rest, :global

  slot :preview, doc: "optional popover body shown when clicked" do
    attr :title, :string
  end

  def citation(%{preview: [_ | _], id: nil}) do
    raise ArgumentError, "citation/1 requires an :id when :preview is set"
  end

  def citation(%{preview: [preview | _]} = assigns) do
    assigns =
      assign(assigns,
        preview_slot: preview,
        safe_href: safe_href(assigns.href),
        resolved_rel: resolved_rel(assigns.target, assigns.rel)
      )

    ~H"""
    <span class={["ui-citation-wrap", @class]} {@rest}>
      <button
        id={"#{@id}-trigger"}
        type="button"
        popovertarget={@id}
        aria-haspopup="dialog"
        aria-label={@label}
        title={@label}
        class="ui-citation"
      >
        {@index}
      </button>
      <.popover
        id={@id}
        for={"#{@id}-trigger"}
        side="top"
        inline
        aria-label={!@preview_slot[:title] && @label}
        class="w-72"
      >
        <:title :if={@preview_slot[:title]}>{@preview_slot[:title]}</:title>
        <span class="block text-xs leading-relaxed">
          {render_slot(@preview_slot)}
        </span>
        <span :if={@safe_href} class="mt-2 block">
          <.text_link href={@safe_href} target={@target} rel={@resolved_rel}>
            {gettext("Open source")}
          </.text_link>
        </span>
      </.popover>
    </span>
    """
  end

  def citation(assigns) do
    assigns =
      assign(assigns,
        safe_href: safe_href(assigns.href),
        resolved_rel: resolved_rel(assigns.target, assigns.rel)
      )

    ~H"""
    <.link
      :if={@safe_href}
      href={@safe_href}
      target={@target}
      rel={@resolved_rel}
      aria-label={@label}
      title={@label}
      class={["ui-citation", @class]}
      {@rest}
    >
      {@index}
    </.link>
    <span :if={!@safe_href} title={@label} class={["ui-citation", @class]} {@rest}>
      <span aria-hidden="true">{@index}</span>
      <span class="sr-only">{@label}</span>
    </span>
    """
  end

  @doc """
  Renders a compact wrapping list of cited sources beneath an assistant
  message.

  Only `http://`, `https://`, `mailto:`, `#` fragment, and single-slash `/`
  relative URLs render as links; other schemes or blank `href` values degrade
  to static pills.

  ## Examples

      <.citation_list>
        <:source index={1} title="middleware/auth.ex" meta="L42–58" href="#src-1" />
        <:source index={2} title="RFC 8725 §3.1" href="https://example.com" target="_blank" />
      </.citation_list>
  """
  attr :label, :string, default: "Sources"
  attr :class, :any, default: nil
  attr :rest, :global

  slot :source, required: true do
    attr :index, :any, required: true
    attr :title, :string, required: true
    attr :href, :string
    attr :target, :string
    attr :rel, :string
    attr :meta, :string, doc: "short muted metadata such as a hostname or line range"
  end

  def citation_list(assigns) do
    ~H"""
    <nav aria-label={@label} class={["ui-citations", @class]} {@rest}>
      <span class="ui-citations-label">{@label}</span>
      <ol class="ui-citations-list">
        <li :for={source <- @source} class="ui-citations-item">
          <% href = safe_href(source[:href]) %>
          <.link
            :if={href}
            href={href}
            target={source[:target]}
            rel={resolved_rel(source[:target], source[:rel])}
            class="ui-citations-link"
          >
            <span class="ui-citations-index">{source.index}</span>
            <span class="ui-citations-title">{source.title}</span>
            <span :if={source[:meta]} class="ui-citations-meta">{source[:meta]}</span>
          </.link>
          <span :if={!href} class="ui-citations-link">
            <span class="ui-citations-index">{source.index}</span>
            <span class="ui-citations-title">{source.title}</span>
            <span :if={source[:meta]} class="ui-citations-meta">{source[:meta]}</span>
          </span>
        </li>
      </ol>
    </nav>
    """
  end

  defp safe_href(href) when is_binary(href) do
    trimmed = String.trim(href)

    cond do
      trimmed == "" ->
        nil

      String.match?(trimmed, ~r/[\x00-\x1F\x7F]/) ->
        nil

      String.starts_with?(trimmed, "#") ->
        trimmed

      String.starts_with?(trimmed, "/") and not String.starts_with?(trimmed, "//") ->
        trimmed

      true ->
        normalize_allowed_scheme(trimmed)
    end
  end

  defp safe_href(_), do: nil

  defp normalize_allowed_scheme(url) do
    case String.split(url, ":", parts: 2) do
      [scheme, rest] ->
        down = String.downcase(scheme)

        cond do
          down in ["http", "https"] and String.starts_with?(rest, "//") ->
            "#{down}:#{rest}"

          down == "mailto" and rest != "" ->
            "mailto:#{rest}"

          true ->
            nil
        end

      _ ->
        nil
    end
  end

  defp resolved_rel("_blank", nil), do: "noopener noreferrer"
  defp resolved_rel(_target, rel), do: rel

  @doc """
  Renders an inline human-in-the-loop card inside a conversation thread.

  Supports two pending modes and a compact resolved state:

    * **Action / tool approval** (no `:question` slots) — displays the inner
      description or parameters with `Approve` and `Deny` buttons (or a custom
      `:actions` slot).
    * **Structured clarification** (1–3 `:question` slots) — renders each
      question with `Forms.choice_group/1` inside a single form submitted via
      `on_submit` (required while `status == "pending"`). Pass `on_change` to
      sync selections on live-updating threads so concurrent patches do not
      reset unchecked/checked choices.
    * **Resolved** (`status` other than `"pending"`) — hides interactive
      controls and renders a compact header with a `status_badge/1` and
      optional `resolved_summary`.

  For standard destructive CRUD actions outside a conversation thread, use
  `Dialogs.confirm_dialog/1` instead.

  ## Examples

      <.approval_card
        id="approve-migrate"
        title="Run database migration on staging"
        on_approve="approve_tool"
        on_deny="deny_tool"
      >
        <.code_block><:line>mix ecto.migrate</:line></.code_block>
      </.approval_card>
  """
  attr :id, :string, required: true
  attr :title, :string, required: true, doc: "short heading naming the requested decision"
  attr :status, :string, default: "pending", values: ~w(pending approved denied answered expired)
  attr :icon, :string, default: "hero-shield-check-mini"
  attr :resolved_summary, :string, default: nil, doc: "compact line shown once resolved"
  attr :class, :any, default: nil
  attr :rest, :global

  attr :on_approve, :any, default: nil
  attr :on_deny, :any, default: nil
  attr :approve_label, :string, default: "Approve"
  attr :deny_label, :string, default: "Deny"
  attr :approve_variant, :string, default: "primary", values: ~w(primary danger)
  attr :phx_target, :any, default: nil

  attr :on_submit, :any, default: nil, doc: "phx-submit event for the structured question form"

  attr :on_change, :any,
    default: nil,
    doc: "optional phx-change event to sync structured question selections across live patches"

  attr :on_cancel, :any, default: nil, doc: "optional secondary Skip/Cancel event"
  attr :submit_label, :string, default: "Submit"
  attr :cancel_label, :string, default: "Skip"

  slot :inner_block, doc: "description, parameters, or code explaining the request"

  slot :question, doc: "1 to 3 multiple-choice questions rendered via Forms.choice_group/1" do
    attr :id, :string
    attr :legend, :string, required: true
    attr :name, :string, required: true
    attr :type, :string, values: ~w(radio checkbox)
    attr :options, :list, required: true
    attr :selected, :any
    attr :allow_empty, :boolean
    attr :hint, :string
    attr :errors, :list
  end

  slot :actions, doc: "optional custom footer actions overriding default Approve/Deny buttons"

  def approval_card(%{status: "pending", question: [_ | _], on_submit: nil}) do
    raise ArgumentError, "approval_card/1 requires :on_submit when :question is set"
  end

  def approval_card(assigns) do
    ~H"""
    <section
      id={@id}
      class={[
        "ui-approval-card",
        "ui-approval-card-#{@status}",
        @status == "pending" && @approve_variant == "danger" && "ui-approval-card-danger",
        @class
      ]}
      {@rest}
    >
      <header class="ui-approval-header">
        <.icon name={approval_icon(@status, @icon)} class="size-4 shrink-0 text-muted" />
        <h3 class="ui-approval-title">{@title}</h3>
        <.status_badge kind={approval_badge_kind(@status)}>
          {approval_badge_label(@status)}
        </.status_badge>
      </header>

      <div :if={@status == "pending" && @question == []} class="ui-approval-body">
        <div :if={@inner_block != []} class="ui-approval-content">
          {render_slot(@inner_block)}
        </div>
        <div :if={@actions != [] || @on_approve || @on_deny} class="ui-approval-footer">
          <%= if @actions != [] do %>
            {render_slot(@actions)}
          <% else %>
            <.button
              :if={@on_deny}
              id={"#{@id}-deny"}
              type="button"
              variant="outline"
              size="sm"
              phx-click={@on_deny}
              phx-target={@phx_target}
              phx-disable-with={gettext("Working…")}
            >
              {@deny_label}
            </.button>
            <.button
              :if={@on_approve}
              id={"#{@id}-approve"}
              type="button"
              variant={@approve_variant}
              size="sm"
              phx-click={@on_approve}
              phx-target={@phx_target}
              phx-disable-with={gettext("Working…")}
            >
              {@approve_label}
            </.button>
          <% end %>
        </div>
      </div>

      <form
        :if={@status == "pending" && @question != []}
        id={"#{@id}-form"}
        method="post"
        phx-submit={@on_submit}
        phx-change={@on_change}
        phx-target={@phx_target}
        class="ui-approval-body"
      >
        <div :if={@inner_block != []} class="ui-approval-content">
          {render_slot(@inner_block)}
        </div>
        <div class="ui-approval-questions">
          <.choice_group
            :for={{question, index} <- Enum.with_index(@question, 1)}
            id={question[:id] || "#{@id}-q-#{index}"}
            type={question[:type] || "radio"}
            legend={question.legend}
            name={question.name}
            options={question.options}
            selected={question[:selected] || []}
            allow_empty={question[:allow_empty] || false}
            hint={question[:hint]}
            errors={question[:errors] || []}
          />
        </div>
        <div class="ui-approval-footer">
          <.button
            :if={@on_cancel}
            id={"#{@id}-cancel"}
            type="button"
            variant="ghost"
            size="sm"
            phx-click={@on_cancel}
            phx-target={@phx_target}
          >
            {@cancel_label}
          </.button>
          <.button
            id={"#{@id}-submit"}
            type="submit"
            variant="primary"
            size="sm"
            phx-disable-with={gettext("Submitting…")}
          >
            {@submit_label}
          </.button>
        </div>
      </form>

      <div :if={@status != "pending" && @resolved_summary} class="ui-approval-resolved">
        {@resolved_summary}
      </div>
    </section>
    """
  end

  defp approval_icon("approved", _icon), do: "hero-check-circle-mini"
  defp approval_icon("answered", _icon), do: "hero-check-circle-mini"
  defp approval_icon("denied", _icon), do: "hero-x-circle-mini"
  defp approval_icon("expired", _icon), do: "hero-clock-mini"
  defp approval_icon(_status, icon), do: icon

  defp approval_badge_kind("approved"), do: "primary"
  defp approval_badge_kind("answered"), do: "primary"
  defp approval_badge_kind("denied"), do: "error"
  defp approval_badge_kind("expired"), do: "error"
  defp approval_badge_kind(_status), do: "neutral"

  defp approval_badge_label("pending"), do: gettext("Pending")
  defp approval_badge_label("approved"), do: gettext("Approved")
  defp approval_badge_label("denied"), do: gettext("Denied")
  defp approval_badge_label("answered"), do: gettext("Answered")
  defp approval_badge_label("expired"), do: gettext("Expired")

  @doc """
  Renders an inline masked secret-entry card inside a conversation thread so
  a credential can be submitted directly to a LiveView handler without ever
  posting it into the message transcript.

  This component intentionally does not accept or echo a secret `value`. Once
  `status` transitions to `"provided"` or `"cancelled"`, the input unmounts
  and only the compact header remains. A colocated `.SecretInput` hook keeps
  the user's unsent draft intact across concurrent LiveView patches while the
  card stays pending.

  ## Examples

      <.secret_card
        id="stripe-secret"
        title="Stripe webhook signing secret"
        on_submit="submit_secret"
        on_cancel="cancel_secret"
      >
        Value is handed directly to the staging runner, never saved in chat.
      </.secret_card>
  """
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :status, :string, default: "pending", values: ~w(pending provided cancelled)
  attr :field_label, :string, default: "Secret value"
  attr :field_name, :string, default: "secret"
  attr :placeholder, :string, default: nil
  attr :on_submit, :any, required: true
  attr :on_cancel, :any, default: nil
  attr :submit_label, :string, default: "Submit secret"
  attr :cancel_label, :string, default: "Cancel"
  attr :phx_target, :any, default: nil
  attr :errors, :list, default: []
  attr :resolved_summary, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global

  slot :inner_block, doc: "plain-language explanation of what the secret is for"

  def secret_card(assigns) do
    ~H"""
    <section
      id={@id}
      class={["ui-approval-card", "ui-approval-card-#{@status}", @class]}
      {@rest}
    >
      <header class="ui-approval-header">
        <.icon name={secret_icon(@status)} class="size-4 shrink-0 text-muted" />
        <h3 class="ui-approval-title">{@title}</h3>
        <.status_badge kind={secret_badge_kind(@status)}>
          {secret_badge_label(@status)}
        </.status_badge>
      </header>

      <form
        :if={@status == "pending"}
        id={"#{@id}-form"}
        method="post"
        phx-submit={@on_submit}
        phx-target={@phx_target}
        autocomplete="off"
        class="ui-approval-body"
      >
        <div :if={@inner_block != []} class="ui-approval-content text-sm text-muted">
          {render_slot(@inner_block)}
        </div>
        <.input
          id={"#{@id}-input"}
          name={@field_name}
          type="password"
          value=""
          label={@field_label}
          placeholder={@placeholder}
          errors={@errors}
          autocomplete="new-password"
          data-1p-ignore="true"
          data-lpignore="true"
          data-bwignore="true"
          phx-hook=".SecretInput"
        />
        <div class="ui-approval-footer">
          <.button
            :if={@on_cancel}
            id={"#{@id}-cancel"}
            type="button"
            variant="ghost"
            size="sm"
            phx-click={@on_cancel}
            phx-target={@phx_target}
          >
            {@cancel_label}
          </.button>
          <.button
            id={"#{@id}-submit"}
            type="submit"
            variant="primary"
            size="sm"
            phx-disable-with={gettext("Submitting…")}
          >
            {@submit_label}
          </.button>
        </div>
      </form>

      <div :if={@status != "pending" && @resolved_summary} class="ui-approval-resolved">
        {@resolved_summary}
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".SecretInput">
        export default {
          beforeUpdate() {
            this._draft = this.el.value
          },

          updated() {
            if (typeof this._draft === "string" && this.el.value !== this._draft) {
              this.el.value = this._draft
            }
          },

          destroyed() {
            this._draft = null
          }
        }
      </script>
    </section>
    """
  end

  defp secret_icon("provided"), do: "hero-check-circle-mini"
  defp secret_icon("cancelled"), do: "hero-x-circle-mini"
  defp secret_icon(_status), do: "hero-key-mini"

  defp secret_badge_kind("provided"), do: "primary"
  defp secret_badge_kind("cancelled"), do: "error"
  defp secret_badge_kind(_status), do: "neutral"

  defp secret_badge_label("pending"), do: gettext("Pending")
  defp secret_badge_label("provided"), do: gettext("Provided")
  defp secret_badge_label("cancelled"), do: gettext("Cancelled")
end
