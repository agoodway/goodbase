defmodule GoodBaseWeb.Components.Dialogs do
  @moduledoc """
  The dialogs pattern: modal windows that take the page's full attention,
  for a form, a message or a confirmation.

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. Components here take generic attributes and
  slots and know nothing about any feature; a page maps its records to them.
  """
  use Phoenix.Component
  use Gettext, backend: GoodBaseWeb.Gettext

  import GoodBaseWeb.Components.Actions

  @doc """
  Renders a modal dialog for a form or a message. The caller decides when
  it is shown, by rendering it conditionally, and names the event that
  closes it.

  Escape, the ESC button and a click outside the panel all run
  `on_cancel`: an event name, or a `JS` command such as `JS.patch(path)` for
  a dialog its URL opens. Keyboard focus moves into the dialog when it opens, stays
  inside it, and returns to the control that opened it when it closes.

  Put the closing buttons in `dialog_actions/1`. For a one-action
  confirmation use `confirm_dialog/1`.

  ## Examples

      <.editor_dialog :if={@show} id="create-key" title="Create API key" on_cancel="cancel">
        <.form for={@form} phx-submit="create">
          <.input field={@form[:name]} label="Name" />
          <.dialog_actions>
            <.button type="button" variant="ghost" phx-click="cancel">Cancel</.button>
            <.button variant="primary">Create key</.button>
          </.dialog_actions>
        </.form>
      </.editor_dialog>
  """
  attr :id, :string, required: true
  attr :title, :string, required: true

  attr :on_cancel, :any,
    required: true,
    doc: "the event pushed when the dialog is dismissed, or a `JS` command such as `JS.patch/1`"

  attr :size, :string, default: "md", values: ~w(sm md lg), doc: "lg fits a full-size image"
  slot :inner_block, required: true

  def editor_dialog(assigns) do
    ~H"""
    <div
      id={@id}
      class="modal-terminal"
      role="dialog"
      aria-modal="true"
      aria-labelledby={"#{@id}-title"}
      phx-window-keydown={@on_cancel}
      phx-key="Escape"
      phx-hook=".DialogFocus"
      data-focus-first={"##{@id}-body"}
    >
      <div class="modal-backdrop-blur" aria-hidden="true" phx-click={@on_cancel}></div>
      <.focus_wrap id={"#{@id}-panel"} class={["modal-panel", "modal-panel-#{@size}"]}>
        <div class="modal-header">
          <h2 id={"#{@id}-title"} class="modal-title">{@title}</h2>
          <button
            type="button"
            class="modal-close-btn"
            aria-label={gettext("close")}
            phx-click={@on_cancel}
          >
            ESC
          </button>
        </div>
        <div id={"#{@id}-body"} class="modal-content">
          {render_slot(@inner_block)}
        </div>
      </.focus_wrap>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".DialogFocus">
      // Remembers the control that opened the dialog, moves focus to the
      // first control in the dialog body, and hands focus back on close.
      export default {
        mounted() {
          this.opener = document.activeElement;
          const body = this.el.querySelector(this.el.dataset.focusFirst);
          const first = body && body.querySelector(
            "input:not([type=hidden]), select, textarea, button, a[href], [tabindex]:not([tabindex='-1'])"
          );
          if (first) requestAnimationFrame(() => first.focus());
        },
        destroyed() {
          if (this.opener && this.opener.isConnected) this.opener.focus();
        }
      }
    </script>
    """
  end

  @doc """
  Groups the buttons at the end of an `editor_dialog/1`.
  """
  slot :inner_block, required: true

  def dialog_actions(assigns) do
    ~H"""
    <div class="modal-actions">{render_slot(@inner_block)}</div>
    """
  end

  @doc """
  Renders a confirmation with one action, built on `editor_dialog/1`. Use
  it instead of the browser's `data-confirm`.

  The confirm button's id is the dialog's id followed by `-confirm`.

  ## Examples

      <.confirm_dialog
        :if={@revoke_key}
        id="revoke-key"
        title="Revoke API key"
        confirm_label="Revoke key"
        on_confirm="revoke_key"
        on_cancel="cancel_revoke"
      >
        Anything using this key loses access immediately.
      </.confirm_dialog>
  """
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :confirm_label, :string, required: true

  attr :on_confirm, :any,
    required: true,
    doc: "the event the confirm button pushes, or a `JS` command such as a push with a value"

  attr :on_cancel, :any,
    required: true,
    doc: "the event pushed when the dialog is dismissed, or a `JS` command such as `JS.patch/1`"

  attr :destructive, :boolean, default: true
  slot :inner_block, required: true

  def confirm_dialog(assigns) do
    ~H"""
    <.editor_dialog id={@id} title={@title} on_cancel={@on_cancel} size="sm">
      <div class="text-sm">{render_slot(@inner_block)}</div>
      <.dialog_actions>
        <.button type="button" variant="ghost" phx-click={@on_cancel}>{gettext("Cancel")}</.button>
        <.button
          id={"#{@id}-confirm"}
          type="button"
          variant={if @destructive, do: "danger", else: "primary"}
          phx-click={@on_confirm}
        >
          {@confirm_label}
        </.button>
      </.dialog_actions>
    </.editor_dialog>
    """
  end

  @doc """
  Renders a sheet: a panel that slides in from an edge of the window, to
  edit or inspect something while the page behind stays in view, such as a
  row's details beside its list. `side="bottom"` is the drawer for phones:
  a short sheet of choices or a filter form.

  It behaves like `editor_dialog/1`: the caller renders it conditionally and
  names what closes it in `on_cancel`, which Escape, the ESC button and a
  click on the backdrop all run. Focus moves into the body when it opens,
  stays inside, and returns to the opener on close. The body scrolls; put
  the closing buttons in the `:footer` slot, which stays in view.

  ## Examples

      <.sheet :if={@editing} id="edit-member" title="Edit member" on_cancel="close">
        <:description>Changes apply when you save.</:description>
        <.form for={@form} id="member-form" phx-submit="save">
          <.input field={@form[:name]} label="Name" />
        </.form>
        <:footer>
          <.button type="button" variant="ghost" phx-click="close">Cancel</.button>
          <.button form="member-form" variant="primary">Save member</.button>
        </:footer>
      </.sheet>
  """
  attr :id, :string, required: true
  attr :title, :string, required: true

  attr :on_cancel, :any,
    required: true,
    doc: "the event pushed when the sheet is dismissed, or a `JS` command such as `JS.patch/1`"

  attr :side, :string, default: "right", values: ~w(right left top bottom)
  slot :description
  slot :footer
  slot :inner_block, required: true

  def sheet(assigns) do
    ~H"""
    <div
      id={@id}
      class={["ui-sheet", "ui-sheet-#{@side}"]}
      role="dialog"
      aria-modal="true"
      aria-labelledby={"#{@id}-title"}
      aria-describedby={@description != [] && "#{@id}-description"}
      phx-window-keydown={@on_cancel}
      phx-key="Escape"
      phx-hook=".DialogFocus"
      data-focus-first={"##{@id}-body"}
    >
      <div class="modal-backdrop-blur" aria-hidden="true" phx-click={@on_cancel}></div>
      <.focus_wrap id={"#{@id}-panel"} class="ui-sheet-panel">
        <div class="modal-header">
          <h2 id={"#{@id}-title"} class="modal-title">{@title}</h2>
          <button
            type="button"
            class="modal-close-btn"
            aria-label={gettext("close")}
            phx-click={@on_cancel}
          >
            ESC
          </button>
        </div>
        <div id={"#{@id}-body"} class="ui-sheet-body">
          <p :if={@description != []} id={"#{@id}-description"} class="mb-4 text-sm text-muted">
            {render_slot(@description)}
          </p>
          {render_slot(@inner_block)}
        </div>
        <div :if={@footer != []} class="ui-sheet-footer">{render_slot(@footer)}</div>
      </.focus_wrap>
    </div>
    """
  end
end
