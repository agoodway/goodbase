defmodule GoodBaseWeb.Components.Forms do
  @moduledoc """
  The forms pattern: entering and choosing values. Fields, choice lists,
  file uploads and the button row that ends a form.

  One of the pattern modules described in `DESIGN.md`, all imported in
  `GoodBaseWeb.html_helpers/0`. Components here take generic attributes and
  slots and know nothing about any feature; a page maps its records to them.
  """
  use Phoenix.Component
  use Gettext, backend: GoodBaseWeb.Gettext

  import GoodBaseWeb.CoreComponents
  import GoodBaseWeb.Components.Actions, only: [popover: 1]

  alias Phoenix.HTML.Form

  @doc """
  Renders an input with label and error messages.

  A `Phoenix.HTML.FormField` may be passed as argument,
  which is used to retrieve the input name, id, and values.
  Otherwise all attributes may be passed explicitly.

  An invalid field shows an icon and the message under it. Each message
  has an id that the field names in `aria-describedby`.

  ## Types

  This function accepts all HTML input types, considering that:

    * You may also set `type="select"` to render a `<select>` tag

    * `type="checkbox"` is used exclusively to render boolean values

    * For live file uploads, use `upload/1`

  For radio buttons, use `choice_group/1` with `type="radio"`.

  ## Examples

  ```heex
  <.input field={@form[:email]} type="email" label="Email" />
  <.input field={@form[:type]} type="select" label="Type" options={["Admin": "admin"]} />
  ```

  For what `options` accepts, see
  [`options_for_select`](https://phoenix-html.hexdocs.pm/Phoenix.HTML.Form.html#options_for_select/2).
  """
  attr :id, :any, default: nil
  attr :name, :any
  attr :label, :string, default: nil
  attr :value, :any

  attr :type, :string,
    default: "text",
    values: ~w(checkbox color date datetime-local email file month number password
               search select tel text textarea time url week hidden)

  attr :field, Phoenix.HTML.FormField,
    doc: "a form field struct retrieved from the form, for example: @form[:email]"

  attr :errors, :list, default: []
  attr :checked, :boolean, doc: "the checked flag for checkbox inputs"
  attr :prompt, :string, default: nil, doc: "the prompt for select inputs"
  attr :options, :list, doc: "the options to pass to Phoenix.HTML.Form.options_for_select/2"
  attr :multiple, :boolean, default: false, doc: "the multiple flag for select inputs"
  attr :class, :any, default: nil, doc: "the input class to use over defaults"
  attr :error_class, :any, default: nil, doc: "the input error class to use over defaults"
  attr :hint, :string, default: nil, doc: "help text shown below a text-like input"

  attr :rest, :global,
    include: ~w(accept aria-describedby autocomplete capture cols disabled form list max maxlength
                min minlength multiple pattern placeholder readonly required rows size step)

  def input(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id)
    |> assign(:errors, Enum.map(errors, &translate_error(&1)))
    |> assign_new(:name, fn -> if assigns.multiple, do: field.name <> "[]", else: field.name end)
    |> assign_new(:value, fn -> field.value end)
    |> input()
  end

  def input(%{type: "hidden"} = assigns) do
    ~H"""
    <input type="hidden" id={@id} name={@name} value={@value} {@rest} />
    """
  end

  def input(%{type: "checkbox"} = assigns) do
    assigns =
      assign_new(assigns, :checked, fn ->
        Form.normalize_value("checkbox", assigns[:value])
      end)

    ~H"""
    <div class="ui-field">
      <input
        type="hidden"
        name={@name}
        value="false"
        disabled={@rest[:disabled]}
        form={@rest[:form]}
      />
      <label for={@id} class="flex items-center gap-2 text-sm">
        <input
          type="checkbox"
          id={@id}
          name={@name}
          value="true"
          checked={@checked}
          class={@class || "ui-checkbox"}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={error_ids(@id || @name, @errors)}
          {@rest}
        />{@label}
      </label>
      <.field_errors base={@id || @name} errors={@errors} />
    </div>
    """
  end

  def input(%{type: "select"} = assigns) do
    ~H"""
    <div class="ui-field">
      <label :if={@label} for={@id} class="ui-field-label">{@label}</label>
      <div class="relative">
        <select
          id={@id}
          name={@name}
          class={[
            @class || "ui-input ui-select",
            @errors != [] && (@error_class || "ui-input-error")
          ]}
          multiple={@multiple}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={error_ids(@id || @name, @errors)}
          {@rest}
        >
          <option :if={@prompt} value="">{@prompt}</option>
          {Form.options_for_select(@options, @value)}
        </select>
        <.icon :if={!@multiple} name="hero-chevron-down-micro" class="ui-select-icon size-4" />
      </div>
      <.field_errors base={@id || @name} errors={@errors} />
    </div>
    """
  end

  def input(%{type: "textarea"} = assigns) do
    {external_described_by, rest} = Map.pop(assigns.rest, :"aria-describedby")

    assigns =
      assign(assigns,
        rest: rest,
        aria_describedby:
          described_by(
            assigns.id || assigns.name,
            assigns.hint,
            assigns.errors,
            external_described_by
          )
      )

    ~H"""
    <div class="ui-field">
      <label :if={@label} for={@id} class="ui-field-label">{@label}</label>
      <textarea
        id={@id}
        name={@name}
        class={[
          @class || "ui-input ui-textarea",
          @errors != [] && (@error_class || "ui-input-error")
        ]}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={@aria_describedby}
        {@rest}
      >{Form.normalize_value("textarea", @value)}</textarea>
      <p :if={@hint} id={"#{@id || @name}-hint"} class="ui-field-hint">{@hint}</p>
      <.field_errors base={@id || @name} errors={@errors} />
    </div>
    """
  end

  # All other inputs text, datetime-local, url, password, etc. are handled here...
  def input(assigns) do
    {external_described_by, rest} = Map.pop(assigns.rest, :"aria-describedby")

    assigns =
      assign(assigns,
        rest: rest,
        aria_describedby:
          described_by(
            assigns.id || assigns.name,
            assigns.hint,
            assigns.errors,
            external_described_by
          )
      )

    ~H"""
    <div class="ui-field">
      <label :if={@label} for={@id} class="ui-field-label">{@label}</label>
      <input
        type={@type}
        name={@name}
        id={@id}
        value={Form.normalize_value(@type, @value)}
        class={[
          @class || "ui-input",
          @errors != [] && (@error_class || "ui-input-error")
        ]}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={@aria_describedby}
        {@rest}
      />
      <p :if={@hint} id={"#{@id || @name}-hint"} class="ui-field-hint">{@hint}</p>
      <.field_errors base={@id || @name} errors={@errors} />
    </div>
    """
  end

  @doc """
  Renders one bordered checkbox or radio row with a label and an optional
  muted description. For a list of them, use `choice_group/1`.

  A disabled row stays visible and reads as unavailable. Browsers do not
  submit a disabled checkbox; send its value in a hidden input when it must
  be kept.

  ## Examples

      <.check_option id="role-admin" name="role_ids[]" value={role.id} checked={true}>
        Admin
        <:description>Manages members and roles.</:description>
      </.check_option>
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :type, :string, default: "checkbox", values: ~w(checkbox radio)
  attr :checked, :boolean, default: false
  attr :disabled, :boolean, default: false
  slot :inner_block, required: true
  slot :description

  def check_option(assigns) do
    ~H"""
    <label for={@id} class={["ui-check-option", @disabled && "ui-check-option-disabled"]}>
      <input
        type={@type}
        id={@id}
        name={@name}
        value={@value}
        checked={@checked}
        disabled={@disabled}
        class={[if(@type == "radio", do: "ui-radio", else: "ui-checkbox"), "mt-0.5 shrink-0"]}
      />
      <span class="min-w-0">
        <span class="block text-sm font-medium">{render_slot(@inner_block)}</span>
        <span :if={@description != []} class="block text-xs text-muted">
          {render_slot(@description)}
        </span>
      </span>
    </label>
    """
  end

  defp described_by(base, hint, errors, external \\ nil) do
    ids =
      [external, hint && "#{base}-hint", error_ids(base, errors)]
      |> Enum.filter(& &1)

    case ids do
      [] -> nil
      list -> Enum.join(list, " ")
    end
  end

  attr :base, :string, required: true
  attr :errors, :list, required: true

  defp field_errors(assigns) do
    ~H"""
    <p
      :for={{msg, index} <- Enum.with_index(@errors)}
      id={error_id(@base, index)}
      class="ui-field-error"
    >
      <.icon name="hero-exclamation-circle-mini" class="size-4 shrink-0" />
      {msg}
    </p>
    """
  end

  defp error_id(base, index), do: "#{base}-error-#{index}"

  defp error_ids(_base, []), do: nil

  defp error_ids(base, errors) do
    errors
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {_msg, index} -> error_id(base, index) end)
  end

  @doc """
  Renders a list of choices as `check_option/1` rows in a fieldset, such as
  the roles a member holds or the permissions a role grants. The caller maps
  its records to `options`; this component knows nothing about them.

  Each option is a map with `:id` (the input's DOM id), `:value` and
  `:label`, and optionally `:description` and `:disabled`. The checkboxes
  submit `name` (end it in `[]`).

  With `type="radio"` exactly one choice is picked, such as a plan or a
  delivery mode: the radios submit `name` (no `[]`), and `selected` may be
  the one picked value instead of a list.

  Browsers do not submit a disabled checkbox. With `keep_disabled`, a ticked
  option that is disabled is submitted through a hidden input, so saving does
  not drop a choice the user cannot change.

  Browsers send nothing when every box is unticked. With `allow_empty`, a
  blank value is sent first, so the server sees the field and can treat it as
  an empty choice. `hint` adds a line under the options, and `errors` (already
  translated messages) lists what is wrong with the choice.

  ## Examples

      <.choice_group
        legend="Roles"
        name="role_ids[]"
        options={for role <- @roles, do: %{id: "role-\#{role.id}", value: role.id, label: role.name}}
        selected={@selected}
      />

      <.choice_group
        type="radio"
        legend="Plan"
        name="plan"
        options={[%{id: "plan-free", value: "free", label: "Free"}, %{id: "plan-pro", value: "pro", label: "Pro"}]}
        selected={@plan}
      />
  """
  attr :id, :string, default: nil
  attr :type, :string, default: "checkbox", values: ~w(checkbox radio)
  attr :legend, :string, required: true
  attr :name, :string, required: true
  attr :options, :list, required: true
  attr :selected, :any, default: [], doc: "the picked values, or the one picked value"
  attr :keep_disabled, :boolean, default: false
  attr :allow_empty, :boolean, default: false
  attr :hint, :string, default: nil
  attr :errors, :list, default: []

  def choice_group(assigns) do
    assigns =
      assign(assigns, base: assigns.id || assigns.name, selected: List.wrap(assigns.selected))

    ~H"""
    <fieldset
      id={@id}
      class="ui-field"
      aria-describedby={if(@hint || @errors != [], do: described_by(@base, @hint, @errors))}
    >
      <legend class="ui-field-label">{@legend}</legend>
      <input :if={@allow_empty} type="hidden" name={@name} value="" />
      <%= for option <- @options do %>
        <.check_option
          id={option.id}
          type={@type}
          name={@name}
          value={option.value}
          checked={option.value in @selected}
          disabled={option[:disabled] || false}
        >
          {option.label}
          <:description :if={option[:description]}>{option.description}</:description>
        </.check_option>
        <input
          :if={@keep_disabled and option[:disabled] == true and option.value in @selected}
          type="hidden"
          name={@name}
          value={option.value}
        />
      <% end %>
      <p :if={@hint} id={"#{@base}-hint"} class="ui-field-hint">{@hint}</p>
      <.field_errors base={@base} errors={@errors} />
    </fieldset>
    """
  end

  @doc """
  Renders an on/off switch.

  On its own it acts at once, such as a setting in a table row: pass the
  `phx-click` and values that switch it. `label` is then only its
  accessible name, and the On/Off text beside it shows the state.

  Given a `field` (or a `name`), it is a form field instead: it submits
  `"true"` or `"false"` like a checkbox `input/1`, shows `label` beside it
  with an optional `:description`, and lists the field's errors under it.

  ## Examples

      <.switch
        id="flag-switch"
        checked={@flag.enabled}
        label={"\#{@flag.name} on"}
        phx-click="set_enabled"
        phx-value-enabled={to_string(not @flag.enabled)}
      />

      <.switch field={@form[:weekly_digest]} label="Weekly digest">
        <:description>A summary of the week's activity, sent on Mondays.</:description>
      </.switch>
  """
  attr :id, :string, default: nil, doc: "required without `field`"
  attr :field, Phoenix.HTML.FormField, doc: "a form field, making the switch a form field"
  attr :name, :string, default: nil, doc: "the submitted name, making the switch a form field"
  attr :checked, :boolean, default: false
  attr :label, :string, required: true, doc: "the accessible name, shown in a form"
  attr :inline, :boolean, default: false, doc: "show On/Off text instead of the label in a form"
  attr :on_label, :string, default: "On"
  attr :off_label, :string, default: "Off"
  attr :errors, :list, default: []
  attr :rest, :global, include: ~w(disabled form aria-describedby)
  slot :description

  def switch(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id, name: field.name)
    |> assign(:checked, Form.normalize_value("checkbox", field.value))
    |> assign(:errors, Enum.map(errors, &translate_error(&1)))
    |> switch()
  end

  def switch(%{name: name, inline: true} = assigns) when is_binary(name) do
    {external_described_by, rest} = Map.pop(assigns.rest, :"aria-describedby")

    assigns =
      assign(assigns,
        rest: rest,
        describedby:
          [external_described_by, error_ids(assigns.id, assigns.errors)]
          |> Enum.filter(& &1)
          |> Enum.join(" ")
      )

    ~H"""
    <div class="ui-switch-inline">
      <input
        type="hidden"
        name={@name}
        value="false"
        disabled={@rest[:disabled]}
        form={@rest[:form]}
      />
      <label class="ui-switch-row">
        <input
          type="checkbox"
          role="switch"
          id={@id}
          name={@name}
          value="true"
          class="ui-switch"
          checked={@checked}
          aria-label={@label}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@describedby != "" && @describedby}
          {@rest}
        />
        <span aria-hidden="true" class="ui-switch-state ui-switch-state-off">{@off_label}</span>
        <span aria-hidden="true" class="ui-switch-state ui-switch-state-on">{@on_label}</span>
      </label>
      <.field_errors base={@id} errors={@errors} />
    </div>
    """
  end

  def switch(%{name: name} = assigns) when is_binary(name) do
    {external_described_by, rest} = Map.pop(assigns.rest, :"aria-describedby")

    assigns =
      assign(assigns,
        rest: rest,
        describedby:
          [
            external_described_by,
            assigns.description != [] && "#{assigns.id}-description",
            error_ids(assigns.id, assigns.errors)
          ]
          |> Enum.filter(& &1)
          |> Enum.join(" ")
      )

    ~H"""
    <div class="ui-field">
      <input
        type="hidden"
        name={@name}
        value="false"
        disabled={@rest[:disabled]}
        form={@rest[:form]}
      />
      <label for={@id} class="ui-switch-field">
        <input
          type="checkbox"
          role="switch"
          id={@id}
          name={@name}
          value="true"
          class="ui-switch"
          checked={@checked}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@describedby != "" && @describedby}
          {@rest}
        />
        <span class="min-w-0">
          <span class="block text-sm font-medium">{@label}</span>
          <span :if={@description != []} id={"#{@id}-description"} class="block text-xs text-muted">
            {render_slot(@description)}
          </span>
        </span>
      </label>
      <.field_errors base={@id} errors={@errors} />
    </div>
    """
  end

  def switch(assigns) do
    ~H"""
    <label class="ui-switch-row">
      <input
        type="checkbox"
        role="switch"
        id={@id}
        class="ui-switch"
        checked={@checked}
        aria-label={@label}
        {@rest}
      />
      <span aria-hidden="true" class="ui-switch-state ui-switch-state-off">{@off_label}</span>
      <span aria-hidden="true" class="ui-switch-state ui-switch-state-on">{@on_label}</span>
    </label>
    """
  end

  @doc """
  Renders a combobox: a text field that filters a list of options as the
  person types, for a choice among more options than a select reads well
  with, such as a time zone, a country or a member.

  Options are strings, `{label, value}` tuples or maps with `:label` and
  `:value`. Filtering happens in the browser. With `multiple`, chosen
  options show as removable chips, the list stays open, and the field
  submits `name[]` (a blank first, so choosing none still submits).
  `clearable` adds a button that clears the choice.

  The arrow keys move through the shown options, Enter chooses one, Escape
  closes the list, and Backspace in an empty multiple field removes the
  last chip. A choice dispatches `input` on the hidden field, so a form's
  `phx-change` sees it.

  ## Examples

      <.combobox field={@form[:time_zone]} label="Time zone" options={@zones} clearable />

      <.combobox
        field={@form[:labels]}
        label="Labels"
        options={["bug", "billing", "docs", "ops"]}
        multiple
        placeholder="Add a label"
      />
  """
  attr :id, :string, default: nil, doc: "required without `field`"
  attr :field, Phoenix.HTML.FormField
  attr :name, :string, default: nil
  attr :value, :any, default: nil, doc: "the chosen value, or a list of them with `multiple`"
  attr :label, :string, default: nil
  attr :options, :list, required: true
  attr :multiple, :boolean, default: false
  attr :clearable, :boolean, default: false
  attr :placeholder, :string, default: nil
  attr :empty, :string, default: "No matches"
  attr :hint, :string, default: nil
  attr :errors, :list, default: []
  attr :disabled, :boolean, default: false

  def combobox(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id, name: field.name, value: field.value)
    |> assign(:errors, Enum.map(errors, &translate_error(&1)))
    |> combobox()
  end

  def combobox(assigns) do
    options = Enum.map(assigns.options, &combobox_option/1)

    selected =
      assigns.value
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 == ""))

    chosen = Enum.filter(options, &(&1.value in selected))

    assigns =
      assign(assigns,
        options: options,
        selected: selected,
        chosen: chosen,
        text:
          if(assigns.multiple, do: "", else: chosen |> List.first() |> then(&(&1 && &1.label))),
        input_name: if(assigns.multiple, do: assigns.name <> "[]", else: assigns.name),
        describedby: described_by(assigns.id, assigns.hint, assigns.errors)
      )

    ~H"""
    <div class="ui-field">
      <label :if={@label} for={@id} class="ui-field-label">{@label}</label>
      <div
        id={"#{@id}-combobox"}
        class="ui-combobox"
        phx-hook=".Combobox"
        phx-update="ignore"
        data-multiple={@multiple && "true"}
        data-name={@input_name}
        data-selected={Jason.encode!(@selected)}
        data-invalid={@errors != [] && "true"}
      >
        <div
          id={"#{@id}-control"}
          class={[
            "ui-input ui-combobox-control",
            @errors != [] && "ui-input-error",
            @disabled && "ui-combobox-disabled"
          ]}
        >
          <span :if={@multiple} data-combobox-chips class="contents">
            <span :for={option <- @chosen} class="ui-combobox-chip" data-value={option.value}>
              {option.label}
              <button
                type="button"
                data-remove={option.value}
                aria-label={"Remove #{option.label}"}
                disabled={@disabled}
              >
                <.icon name="hero-x-mark-mini" class="size-3" />
              </button>
            </span>
          </span>
          <input
            id={@id}
            type="text"
            role="combobox"
            autocomplete="off"
            aria-autocomplete="list"
            aria-expanded="false"
            aria-controls={"#{@id}-listbox"}
            aria-invalid={@errors != [] && "true"}
            aria-describedby={@describedby}
            value={@text}
            placeholder={@placeholder}
            disabled={@disabled}
            data-combobox-input
            class="ui-combobox-input"
          />
          <button
            :if={@clearable}
            type="button"
            data-combobox-clear
            aria-label={"Clear #{@label || "choice"}"}
            class="ui-combobox-clear"
            hidden={@selected == []}
            disabled={@disabled}
          >
            <.icon name="hero-x-mark-mini" class="size-4" />
          </button>
          <.icon name="hero-chevron-up-down-mini" class="ui-combobox-caret size-4" />
        </div>
        <span data-combobox-values class="hidden">
          <input :if={@multiple} type="hidden" name={@input_name} value="" />
          <input :if={!@multiple && @selected == []} type="hidden" name={@input_name} value="" />
          <input :for={value <- @selected} type="hidden" name={@input_name} value={value} />
        </span>
        <.popover
          id={"#{@id}-panel"}
          for={"#{@id}-control"}
          role={nil}
          arrow={false}
          width="trigger"
          class="ui-combobox-panel"
        >
          <ul id={"#{@id}-listbox"} role="listbox" aria-multiselectable={@multiple && "true"}>
            <li
              :for={{option, index} <- Enum.with_index(@options)}
              id={"#{@id}-option-#{index}"}
              role="option"
              aria-selected={to_string(option.value in @selected)}
              data-value={option.value}
              data-label={option.label}
              class="ui-combobox-option"
            >
              <span class="min-w-0 flex-1 truncate">{option.label}</span>
              <.icon name="hero-check-mini" class="ui-combobox-check size-4" />
            </li>
          </ul>
          <p data-combobox-empty hidden class="ui-combobox-empty">{@empty}</p>
        </.popover>
      </div>
      <p :if={@hint} id={"#{@id}-hint"} class="ui-field-hint">{@hint}</p>
      <.field_errors base={@id} errors={@errors} />
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Combobox">
      // Filters the options as the person types, moves the highlight with the
      // keyboard, and keeps the hidden inputs and chips in step with the choice.
      const esc = (s) => s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`)

      export default {
        mounted() {
          const q = (sel) => this.el.querySelector(sel)
          this.control = q(".ui-combobox-control")
          this.input = q("[data-combobox-input]")
          this.list = q("[role=listbox]")
          this.panel = this.list.closest("[popover]")
          this.values = q("[data-combobox-values]")
          this.chips = q("[data-combobox-chips]")
          this.empty = q("[data-combobox-empty]")
          this.clearButton = q("[data-combobox-clear]")
          this.multiple = this.el.dataset.multiple === "true"
          this.name = this.el.dataset.name

          this.input.addEventListener("input", (e) => {
            e.stopPropagation()
            this.open()
            this.filter()
            this.highlight(this.shown()[0])
          })
          this.input.addEventListener("click", () => this.open())
          this.input.addEventListener("keydown", (e) => this.key(e))
          this.list.addEventListener("mousedown", (e) => e.preventDefault())
          this.list.addEventListener("click", (e) => {
            const option = e.target.closest("[role=option]")
            if (option) this.choose(option)
          })
          this.chips?.addEventListener("click", (e) => {
            const remove = e.target.closest("[data-remove]")
            if (remove) { this.unselect(remove.dataset.remove); this.input.focus() }
          })
          this.clearButton?.addEventListener("click", () => {
            this.chosen().forEach((v) => this.unselect(v))
            this.input.value = ""
            this.filter()
            this.input.focus()
          })
          this.panel.addEventListener("toggle", (e) => {
            if (e.target !== this.panel) return
            const open = e.newState === "open"
            this.input.setAttribute("aria-expanded", String(open))
            if (!open) { this.highlight(null); this.resetText() }
          })
        },

        options() { return [...this.list.querySelectorAll("[role=option]")] },
        shown() { return this.options().filter((o) => !o.hidden) },
        chosen() {
          return [...this.values.querySelectorAll("input")].map((i) => i.value).filter((v) => v !== "")
        },

        open() { if (!this.panel.matches(":popover-open")) { this.filter(); this.panel.showPopover() } },
        close() { if (this.panel.matches(":popover-open")) this.panel.hidePopover() },

        filter() {
          const text = this.input.value.trim().toLowerCase()
          const label = this.multiple ? "" : (this.selectedOption()?.dataset.label || "").toLowerCase()
          // A single choice's own label shows every option, so the list is browsable after choosing.
          const term = text === label ? "" : text
          this.options().forEach((o) => { o.hidden = !o.dataset.label.toLowerCase().includes(term) })
          this.empty.hidden = this.shown().length > 0
        },

        highlight(option) {
          this.options().forEach((o) => o.removeAttribute("data-active"))
          if (option) {
            option.setAttribute("data-active", "true")
            option.scrollIntoView({block: "nearest"})
            this.input.setAttribute("aria-activedescendant", option.id)
          } else {
            this.input.removeAttribute("aria-activedescendant")
          }
          this.active = option
        },

        key(e) {
          const list = this.shown()
          const at = list.indexOf(this.active)
          if (e.key === "ArrowDown" || e.key === "ArrowUp") {
            e.preventDefault()
            this.open()
            const step = e.key === "ArrowDown" ? 1 : -1
            this.highlight(list[(at + step + list.length) % list.length])
          } else if (e.key === "Enter" && this.active && this.panel.matches(":popover-open")) {
            e.preventDefault()
            this.choose(this.active)
          } else if (e.key === "Backspace" && this.multiple && this.input.value === "") {
            const last = this.chosen().pop()
            if (last) this.unselect(last)
          }
        },

        selectedOption() {
          const value = this.chosen()[0]
          return this.options().find((o) => o.dataset.value === value)
        },

        choose(option) {
          const value = option.dataset.value
          if (this.multiple) {
            if (this.chosen().includes(value)) this.unselect(value)
            else this.select(option)
            this.input.value = ""
            this.filter()
          } else {
            this.values.innerHTML = ""
            this.select(option)
            this.close()
          }
        },

        select(option) {
          const {value, label} = option.dataset
          const hidden = document.createElement("input")
          hidden.type = "hidden"
          hidden.name = this.name
          hidden.value = value
          this.values.appendChild(hidden)
          if (this.multiple) {
            this.chips.insertAdjacentHTML("beforeend",
              `<span class="ui-combobox-chip" data-value="${esc(value)}">${esc(label)}` +
              `<button type="button" data-remove="${esc(value)}" aria-label="Remove ${esc(label)}">` +
              `<span class="hero-x-mark-mini size-3"></span></button></span>`)
          } else {
            this.input.value = label
          }
          this.sync(hidden)
        },

        unselect(value) {
          this.values.querySelectorAll("input").forEach((i) => { if (i.value === value) i.remove() })
          this.chips?.querySelectorAll(".ui-combobox-chip").forEach((c) => { if (c.dataset.value === value) c.remove() })
          let hidden = this.values.querySelector("input")
          if (!hidden) {
            hidden = document.createElement("input")
            hidden.type = "hidden"
            hidden.name = this.name
            hidden.value = ""
            this.values.appendChild(hidden)
          }
          if (!this.multiple) this.input.value = ""
          this.sync(hidden)
        },

        resetText() {
          if (this.multiple) { this.input.value = ""; return }
          this.input.value = this.selectedOption()?.dataset.label || ""
        },

        updated() {
          const invalid = this.el.dataset.invalid === "true"
          this.control.classList.toggle("ui-input-error", invalid)
          if (invalid) this.input.setAttribute("aria-invalid", "true")
          else this.input.removeAttribute("aria-invalid")

          const next = JSON.parse(this.el.dataset.selected || "[]")
          const current = this.chosen()
          if (next.length === current.length && next.every((v, i) => v === current[i])) return
          this.setValues(next)
        },

        setValues(values) {
          this.values.innerHTML = ""
          if (this.chips) this.chips.innerHTML = ""

          if (this.multiple) {
            const blank = document.createElement("input")
            blank.type = "hidden"
            blank.name = this.name
            blank.value = ""
            this.values.appendChild(blank)
          }

          const optionsByValue = new Map(this.options().map((o) => [o.dataset.value, o]))
          const matched = values.map((v) => optionsByValue.get(v)).filter(Boolean)

          if (!this.multiple && matched.length === 0) {
            const blank = document.createElement("input")
            blank.type = "hidden"
            blank.name = this.name
            blank.value = ""
            this.values.appendChild(blank)
            this.input.value = ""
          } else {
            matched.forEach((option) => {
              const {value, label} = option.dataset
              const hidden = document.createElement("input")
              hidden.type = "hidden"
              hidden.name = this.name
              hidden.value = value
              this.values.appendChild(hidden)
              if (this.multiple) {
                this.chips.insertAdjacentHTML("beforeend",
                  `<span class="ui-combobox-chip" data-value="${esc(value)}">${esc(label)}` +
                  `<button type="button" data-remove="${esc(value)}" aria-label="Remove ${esc(label)}">` +
                  `<span class="hero-x-mark-mini size-3"></span></button></span>`)
              } else {
                this.input.value = label
              }
            })
          }

          const chosen = this.chosen()
          this.options().forEach((o) => o.setAttribute("aria-selected", String(chosen.includes(o.dataset.value))))
          if (this.clearButton) this.clearButton.hidden = chosen.length === 0
        },

        sync(hidden) {
          const chosen = this.chosen()
          this.options().forEach((o) => o.setAttribute("aria-selected", String(chosen.includes(o.dataset.value))))
          if (this.clearButton) this.clearButton.hidden = chosen.length === 0
          hidden.dispatchEvent(new Event("input", {bubbles: true}))
        }
      }
    </script>
    """
  end

  defp combobox_option(%{label: label, value: value}),
    do: %{label: to_string(label), value: to_string(value)}

  defp combobox_option({label, value}), do: %{label: to_string(label), value: to_string(value)}
  defp combobox_option(value), do: %{label: to_string(value), value: to_string(value)}

  @doc """
  Renders a file upload field for a LiveView upload: a drop zone that also
  opens the file picker, what it accepts, an optional list of already-stored
  files, and a row per chosen file with its optional image preview, progress,
  cancel button and errors.

  Put it in a form with `phx-change`, as LiveView uploads need. Cancel
  pushes `on_cancel` with `ref` (the entry) and `name` (the upload), for
  `cancel_upload(socket, String.to_existing_atom(name), ref)` or
  `GoodBaseWeb.Storage.Upload.cancel_storage_upload/4`.

  Pass `files` as a list of plain maps (`%{id, filename, byte_size, content_type, url, image?}`)
  to render already-stored files above the drop zone, with `on_remove` pushing
  `id` when a user removes one. Pass `disabled` when uploads are turned off.

  ## Examples

      # mount
      allow_upload(socket, :avatar, accept: ~w(.png .jpg), max_file_size: 2_000_000)

      <.form for={@form} id="avatar-form" phx-change="validate" phx-submit="save">
        <.upload upload={@uploads.avatar} label="Avatar" preview />
      </.form>
  """
  attr :upload, Phoenix.LiveView.UploadConfig, required: true
  attr :label, :string, required: true
  attr :hint, :string, default: nil
  attr :on_cancel, :string, default: "cancel-upload"
  attr :target, :any, default: nil, doc: "the phx-target of cancel and remove events"
  attr :preview, :boolean, default: false, doc: "show thumbnails for chosen image entries"
  attr :files, :list, default: [], doc: "already-stored files to display alongside the picker"

  attr :on_remove, :string,
    default: nil,
    doc: "event pushed with `id` when removing an existing file"

  attr :disabled, :boolean, default: false, doc: "disable the drop zone and file picker"
  attr :disabled_reason, :string, default: nil, doc: "explanation shown while disabled"

  def upload(assigns) do
    assigns =
      assign(assigns,
        base: assigns.upload.ref,
        limits: upload_limits(assigns.upload),
        errors: Enum.map(upload_errors(assigns.upload), &upload_error/1)
      )

    ~H"""
    <div class="ui-field">
      <span class="ui-field-label" id={"#{@base}-label"}>{@label}</span>
      <ul :if={@files != []} class="ui-upload-files">
        <li :for={file <- @files} id={"#{@base}-file-#{file.id}"} class="ui-upload-file">
          <img
            :if={@preview && file[:image?] && file[:url]}
            src={file.url}
            alt={file.filename}
            class="ui-upload-preview"
          />
          <div class="min-w-0 flex-1">
            <%= if file[:url] do %>
              <a
                href={file.url}
                target="_blank"
                rel="noopener noreferrer"
                class="block truncate font-mono text-xs text-primary hover:underline"
              >
                {file.filename}
              </a>
            <% else %>
              <span class="block truncate font-mono text-xs">{file.filename}</span>
            <% end %>
            <span :if={file[:byte_size]} class="font-mono text-[11px] text-muted">
              {format_bytes(file.byte_size)}
            </span>
          </div>
          <button
            :if={@on_remove}
            type="button"
            class="ui-upload-remove"
            phx-click={@on_remove}
            phx-value-id={file.id}
            phx-target={@target}
            aria-label={gettext("Remove %{name}", name: file.filename)}
          >
            <.icon name="hero-x-mark-mini" class="size-4" />
          </button>
        </li>
      </ul>
      <label
        class={["ui-upload-drop", @disabled && "ui-upload-drop-disabled"]}
        phx-drop-target={unless(@disabled, do: @upload.ref)}
        aria-disabled={@disabled && "true"}
      >
        <.icon name="hero-arrow-up-tray" class="size-5 text-muted" />
        <%= if @disabled do %>
          <span class="text-sm text-muted">
            {@disabled_reason || gettext("File uploads are currently disabled.")}
          </span>
        <% else %>
          <span :if={@upload.max_entries > 1} class="text-sm">
            {gettext("Drop files here or")}
            <span class="text-primary">{gettext("choose files")}</span>
          </span>
          <span :if={@upload.max_entries == 1} class="text-sm">
            {gettext("Drop a file here or")}
            <span class="text-primary">{gettext("choose one")}</span>
          </span>
          <span id={"#{@base}-limits"} class="font-mono text-xs text-muted">{@limits}</span>
        <% end %>
        <.live_file_input
          upload={@upload}
          disabled={@disabled}
          class="sr-only"
          aria-labelledby={"#{@base}-label"}
          aria-describedby={
            String.trim(
              "#{unless(@disabled, do: "#{@base}-limits")} #{described_by(@base, @hint, @errors)}"
            )
          }
        />
      </label>
      <p :if={@hint} id={"#{@base}-hint"} class="ui-field-hint">{@hint}</p>
      <.field_errors base={@base} errors={@errors} />
      <ul :if={@upload.entries != []} class="ui-upload-entries">
        <li :for={entry <- @upload.entries} id={"#{@base}-#{entry.ref}"} class="ui-upload-entry">
          <div class="flex items-center gap-2">
            <.live_img_preview
              :if={@preview && image_entry?(entry)}
              entry={entry}
              class="ui-upload-preview"
            />
            <span class="min-w-0 flex-1 truncate font-mono text-xs">{entry.client_name}</span>
            <span class="font-mono text-xs text-muted">{entry.progress}%</span>
            <button
              type="button"
              class="ui-upload-cancel"
              phx-click={@on_cancel}
              phx-value-ref={entry.ref}
              phx-value-name={@upload.name}
              phx-target={@target}
              aria-label={gettext("Cancel %{name}", name: entry.client_name)}
            >
              <.icon name="hero-x-mark-mini" class="size-4" />
            </button>
          </div>
          <progress
            class="ui-progress"
            value={entry.progress}
            max="100"
            aria-label={gettext("%{name} uploaded", name: entry.client_name)}
          >
            {entry.progress}%
          </progress>
          <.field_errors
            base={"#{@base}-#{entry.ref}"}
            errors={Enum.map(upload_errors(@upload, entry), &upload_error/1)}
          />
        </li>
      </ul>
    </div>
    """
  end

  defp image_entry?(%{client_type: "image/" <> _}), do: true
  defp image_entry?(_entry), do: false

  defp upload_limits(upload) do
    accept = if is_binary(upload.accept), do: String.replace(upload.accept, ",", ", ")
    size = gettext("up to %{size}", size: format_bytes(upload.max_file_size))

    files =
      if upload.max_entries > 1, do: gettext("at most %{count} files", count: upload.max_entries)

    Enum.join(Enum.reject([accept, size, files], &is_nil/1), " · ")
  end

  defp format_bytes(bytes) when bytes >= 1_000_000, do: "#{decimal(bytes / 1_000_000)} MB"
  defp format_bytes(bytes) when bytes >= 1_000, do: "#{decimal(bytes / 1_000)} KB"
  defp format_bytes(bytes), do: "#{bytes} B"

  defp decimal(number) when number == trunc(number), do: trunc(number)
  defp decimal(number), do: Float.round(number, 1)

  defp upload_error(:too_large), do: gettext("The file is too large.")
  defp upload_error(:not_accepted), do: gettext("This type of file is not accepted.")
  defp upload_error(:too_many_files), do: gettext("Too many files. Remove one to continue.")
  defp upload_error(:external_client_failure), do: gettext("The upload failed. Try again.")
  defp upload_error(:storage_disabled), do: gettext("File uploads are currently disabled.")
  defp upload_error(:unauthorized), do: gettext("You do not have permission to upload files.")
  defp upload_error(:invalid_filename), do: gettext("This filename is not allowed.")
  defp upload_error(:missing_bucket), do: gettext("Storage bucket is not configured.")
  defp upload_error(:missing_credentials), do: gettext("Storage credentials are not configured.")

  defp upload_error(:direct_upload_unsupported),
    do: gettext("Direct uploads are not supported by the active storage backend.")

  defp upload_error(%{__struct__: Waffle.LiveView.Error, message: message})
       when is_binary(message),
       do: message

  defp upload_error(other), do: gettext("The upload failed (%{reason}).", reason: inspect(other))

  @doc """
  Groups the buttons at the end of a form.

  ## Examples

      <.form_actions>
        <.button variant="primary">Save password</.button>
      </.form_actions>
  """
  slot :inner_block, required: true

  def form_actions(assigns) do
    ~H"""
    <div class="ui-form-actions">{render_slot(@inner_block)}</div>
    """
  end
end
