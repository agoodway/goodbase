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
    include: ~w(accept autocomplete capture cols disabled form list max maxlength min minlength
                multiple pattern placeholder readonly required rows size step)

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
        aria-describedby={error_ids(@id || @name, @errors)}
        {@rest}
      >{Form.normalize_value("textarea", @value)}</textarea>
      <.field_errors base={@id || @name} errors={@errors} />
    </div>
    """
  end

  # All other inputs text, datetime-local, url, password, etc. are handled here...
  def input(assigns) do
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
        aria-describedby={described_by(@id || @name, @hint, @errors)}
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

  defp described_by(base, nil, errors), do: error_ids(base, errors)

  defp described_by(base, _hint, errors),
    do: Enum.join(["#{base}-hint" | List.wrap(error_ids(base, errors))], " ")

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
  Renders an on/off switch that acts at once, such as a setting in a table
  row. Pass the `phx-click` and values that switch it; the label beside it
  shows the state. Use `input/1` with `type="checkbox"` for a choice that is
  saved with a form.

  ## Examples

      <.switch
        id="flag-switch"
        checked={@flag.enabled}
        label={"\#{@flag.name} on"}
        phx-click="set_enabled"
        phx-value-enabled={to_string(not @flag.enabled)}
      />
  """
  attr :id, :string, required: true
  attr :checked, :boolean, default: false
  attr :label, :string, required: true, doc: "the accessible name"
  attr :on_label, :string, default: "On"
  attr :off_label, :string, default: "Off"
  attr :rest, :global, include: ~w(disabled)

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
      <span class={["ui-switch-state", @checked && "ui-switch-state-on"]}>
        {if @checked, do: @on_label, else: @off_label}
      </span>
    </label>
    """
  end

  @doc """
  Renders a file upload field for a LiveView upload: a drop zone that also
  opens the file picker, what it accepts, and a row per chosen file with
  its progress, a cancel button and its errors.

  Put it in a form with `phx-change`, as LiveView uploads need. Cancel
  pushes `on_cancel` with `ref` (the entry) and `name` (the upload), for
  `cancel_upload(socket, String.to_existing_atom(name), ref)`.

  ## Examples

      # mount
      allow_upload(socket, :avatar, accept: ~w(.png .jpg), max_file_size: 2_000_000)

      <.form for={@form} id="avatar-form" phx-change="validate" phx-submit="save">
        <.upload upload={@uploads.avatar} label="Avatar" />
      </.form>
  """
  attr :upload, Phoenix.LiveView.UploadConfig, required: true
  attr :label, :string, required: true
  attr :hint, :string, default: nil
  attr :on_cancel, :string, default: "cancel-upload"
  attr :target, :any, default: nil, doc: "the phx-target of the cancel event"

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
      <label class="ui-upload-drop" phx-drop-target={@upload.ref}>
        <.icon name="hero-arrow-up-tray" class="size-5 text-muted" />
        <span :if={@upload.max_entries > 1} class="text-sm">
          {gettext("Drop files here or")}
          <span class="text-primary">{gettext("choose files")}</span>
        </span>
        <span :if={@upload.max_entries == 1} class="text-sm">
          {gettext("Drop a file here or")}
          <span class="text-primary">{gettext("choose one")}</span>
        </span>
        <span id={"#{@base}-limits"} class="font-mono text-xs text-muted">{@limits}</span>
        <.live_file_input
          upload={@upload}
          class="sr-only"
          aria-labelledby={"#{@base}-label"}
          aria-describedby={String.trim("#{@base}-limits #{described_by(@base, @hint, @errors)}")}
        />
      </label>
      <p :if={@hint} id={"#{@base}-hint"} class="ui-field-hint">{@hint}</p>
      <.field_errors base={@base} errors={@errors} />
      <ul :if={@upload.entries != []} class="ui-upload-entries">
        <li :for={entry <- @upload.entries} id={"#{@base}-#{entry.ref}"} class="ui-upload-entry">
          <div class="flex items-center gap-2">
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
