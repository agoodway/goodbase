defmodule GoodBaseWeb.Admin.TemplatesLive.Edit do
  @moduledoc """
  Edits one template's override across any registered `GoodBase.Templates.Kind`.

  Form fields are generated dynamically from `kind.parts(template)`, and the
  preview panel renders `kind.preview_component/0` (falling back to
  `GoodBaseWeb.Admin.TemplatesLive.Previews.default_preview/1`).

  Superadmins can also edit the sample JSON values live in the browser to test
  edge cases (long names, missing fields, emoji/UCS-2 SMS segments, Markdown
  formatting, etc.). Edited sample values stay ephemeral in the LiveView
  session and drive both the live preview and any kind test action; saving
  still validates strictly against the catalog's canonical `template.sample`.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Templates
  alias GoodBase.Templates.Catalog
  alias GoodBase.Templates.Kinds.{Component, Email}
  alias GoodBaseWeb.Admin.TemplatesLive.Previews

  @impl true
  def mount(%{"key" => key}, _session, socket) do
    case Templates.get(key) do
      {:ok, template, override} ->
        kind = Catalog.fetch_kind!(template.kind)
        parts = kind.parts(template)

        test_action =
          if function_exported?(kind, :test_action, 0), do: kind.test_action(), else: nil

        default_sample_json = Jason.encode!(template.sample, pretty: true)

        {:ok,
         socket
         |> assign(
           page_title: template.label,
           template: template,
           kind: kind,
           parts: parts,
           test_action: test_action,
           sample_json: default_sample_json,
           preview_sample: template.sample,
           sample_error: nil,
           sample_modified?: false,
           confirm_reset: false
         )
         |> load(override)}

      {:error, :not_found} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  defp load(socket, override) do
    params =
      Templates.sources(socket.assigns.template, override)
      |> Map.new(fn {part, source} -> {to_string(part), source} end)

    socket |> assign(:override, override) |> update_form(params)
  end

  defp update_form(socket, params) do
    %{template: template, override: override, preview_sample: preview_sample} = socket.assigns
    changeset = Templates.change(template, override, params)

    assign(socket,
      params: params,
      changeset: changeset,
      form: editor_form(params, changeset),
      preview: Templates.preview(template, changeset, preview_sample)
    )
  end

  defp editor_form(params, changeset) do
    to_form(params, as: :template, errors: changeset.errors)
  end

  @impl true
  def handle_event("validate", %{"template" => %{} = params}, socket) do
    {:noreply, update_form(socket, take_parts(params, socket.assigns.parts))}
  end

  def handle_event("save", %{"template" => %{} = params}, socket) do
    %{template: template, parts: parts, current_scope: scope} = socket.assigns
    clean_params = take_parts(params, parts)

    case Templates.save(template.key, clean_params, scope.user) do
      {:ok, override} ->
        message = if override, do: "Saved.", else: "Saved. This template uses its defaults."
        {:noreply, socket |> load(override) |> clear_flash(:error) |> put_flash(:info, message)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply,
         socket
         |> update_form(clean_params)
         |> put_flash(:error, "Not saved. Fix the errors under the fields.")}
    end
  end

  def handle_event("update_sample", %{"sample" => %{"json" => raw_json}}, socket)
      when is_binary(raw_json) do
    %{template: template, changeset: changeset} = socket.assigns

    case Jason.decode(raw_json) do
      {:ok, %{} = map} ->
        {:noreply,
         assign(socket,
           sample_json: raw_json,
           preview_sample: map,
           sample_error: nil,
           sample_modified?: map != template.sample,
           preview: Templates.preview(template, changeset, map)
         )}

      {:ok, _non_object} ->
        {:noreply,
         assign(socket,
           sample_json: raw_json,
           sample_error: "Sample data must be a JSON object.",
           sample_modified?: true
         )}

      {:error, %Jason.DecodeError{} = error} ->
        {:noreply,
         assign(socket,
           sample_json: raw_json,
           sample_error: "Invalid JSON: #{Exception.message(error)}",
           sample_modified?: true
         )}
    end
  end

  def handle_event("reset_sample", _params, socket) do
    %{template: template, changeset: changeset} = socket.assigns

    {:noreply,
     assign(socket,
       sample_json: Jason.encode!(template.sample, pretty: true),
       preview_sample: template.sample,
       sample_error: nil,
       sample_modified?: false,
       preview: Templates.preview(template, changeset, template.sample)
     )}
  end

  def handle_event("send_test", _params, socket) do
    %{
      template: template,
      changeset: changeset,
      current_scope: scope,
      preview_sample: preview_sample
    } = socket.assigns

    case Templates.send_test(template, changeset, scope.user, preview_sample) do
      {:ok, message} ->
        {:noreply, put_flash(socket, :info, message)}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("ask_reset", _params, socket),
    do: {:noreply, assign(socket, :confirm_reset, socket.assigns.override != nil)}

  def handle_event("cancel_reset", _params, socket),
    do: {:noreply, assign(socket, :confirm_reset, false)}

  def handle_event("reset", _params, socket) do
    :ok = Templates.reset(socket.assigns.template.key, socket.assigns.current_scope)

    {:noreply,
     socket
     |> assign(:confirm_reset, false)
     |> load(nil)
     |> put_flash(:info, "Reset. This template uses its defaults.")}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp take_parts(params, parts) do
    Map.new(parts, fn part ->
      key = to_string(part.name)
      value = params[key]
      {key, if(is_binary(value), do: value, else: "")}
    end)
  end

  defp render_preview(kind, template, preview, changeset) do
    assigns = %{
      __changed__: nil,
      template: template,
      kind: kind,
      preview: preview,
      changeset: changeset
    }

    case function_exported?(kind, :preview_component, 0) && kind.preview_component() do
      {mod, fun} when is_atom(mod) and is_atom(fun) ->
        apply(mod, fun, [assigns])

      _ ->
        Previews.default_preview(assigns)
    end
  end

  defp part_label(parts, name) when is_binary(name) do
    case Enum.find(parts, &(to_string(&1.name) == name)) do
      %{label: label} -> String.downcase(label)
      nil -> name
    end
  end

  defp part_label(_parts, other), do: to_string(other)

  defp component_format_label(template) do
    if template.kind == Component.key() do
      case Component.format(template) do
        :html -> "HTML"
        :markdown -> "Markdown"
        :text -> "Text"
      end
    end
  end

  defp sample_rows(json) when is_binary(json) do
    lines = json |> String.split("\n") |> length()
    lines |> max(3) |> min(16)
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        format_label: component_format_label(assigns.template),
        supports_slot?:
          assigns.template.kind == Component.key() and Component.supports_slot?(assigns.template)
      )

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Template"
      active={:templates}
    >
      <:actions>
        <.button
          id="template-back"
          navigate={~p"/admin/templates?kind=#{@template.kind}"}
          variant="ghost"
          size="sm"
          icon="hero-arrow-left-mini"
        >
          All templates
        </.button>
      </:actions>

      <div class="space-y-1">
        <p class="flex flex-wrap items-center gap-2">
          <span id="template-label" class="text-base font-medium">{@template.label}</span>
          <.tag id="template-kind-tag">{@kind.label()}</.tag>
          <.tag :if={@format_label} id="template-format-tag">{@format_label}</.tag>
          <.tag :if={@supports_slot?} id="template-slot-tag">Slot</.tag>
          <.tag>{@template.key}</.tag>
          <.status_badge
            id="template-status"
            kind={if(@override, do: "primary", else: "neutral")}
          >
            {if @override, do: "Customized", else: "Default"}
          </.status_badge>
        </p>
        <p class="text-sm text-muted">{@template.description}</p>
      </div>

      <.notice
        :if={@override && @override.last_fallback_at}
        id="template-fallback-notice"
        kind="warning"
      >
        On {Calendar.strftime(@override.last_fallback_at, "%Y-%m-%d %H:%M")} UTC the {part_label(
          @parts,
          @override.last_fallback_part
        )} failed to render ({@override.last_fallback_code}),
        and the template used the default instead. Saving clears this.
      </.notice>

      <div class="grid gap-6 lg:grid-cols-2">
        <.form
          for={@form}
          id="template-form"
          phx-change="validate"
          phx-submit="save"
          class="min-w-0"
        >
          <%= for part <- @parts do %>
            <.input
              :if={part.input == :text}
              field={@form[part.name]}
              label={part.label}
              hint={part.help}
              autocomplete="off"
              phx-debounce="300"
              class="ui-input font-mono text-xs"
            />
            <.input
              :if={part.input == :textarea}
              field={@form[part.name]}
              type="textarea"
              label={part.label}
              hint={part.help}
              rows={part.rows}
              phx-debounce="300"
              class="ui-input ui-textarea font-mono text-xs"
            />
          <% end %>

          <p :if={@template.kind == Email.key()} class="mb-4 text-xs text-muted">
            The HTML body is placed inside the <.text_link
              id="template-layout-link"
              navigate={~p"/admin/templates/layout"}
            >HTML layout</.text_link>.
            A part left blank or equal to the default follows the default.
          </p>

          <p :if={@template.kind != Email.key()} class="mb-4 text-xs text-muted">
            A part left blank or equal to the default follows the default.
          </p>

          <.form_actions>
            <.button id="save-template" variant="primary" phx-disable-with="Saving...">
              Save
            </.button>
            <.button
              :if={@test_action}
              id="send-test-template"
              type="button"
              phx-click="send_test"
              phx-disable-with="Sending..."
              icon="hero-paper-airplane-mini"
            >
              {@test_action.label}
            </.button>
            <.button
              :if={@override}
              id="reset-template"
              type="button"
              variant="ghost"
              phx-click="ask_reset"
              icon="hero-arrow-uturn-left-mini"
            >
              Reset to default
            </.button>
          </.form_actions>
        </.form>

        <div class="min-w-0 space-y-4">
          <.panel id="template-preview" title="Preview" icon="hero-eye">
            {render_preview(@kind, @template, @preview, @changeset)}
          </.panel>

          <.panel id="template-sample-panel" title="Preview sample data" icon="hero-code-bracket">
            <:actions>
              <.button
                :if={@sample_modified?}
                id="reset-sample-data"
                type="button"
                variant="ghost"
                size="sm"
                phx-click="reset_sample"
                icon="hero-arrow-uturn-left-mini"
              >
                Reset sample
              </.button>
            </:actions>

            <form id="template-sample-form" phx-change="update_sample">
              <.input
                id="template-sample-json"
                name="sample[json]"
                type="textarea"
                label="Variables (JSON)"
                value={@sample_json}
                rows={sample_rows(@sample_json)}
                phx-debounce="250"
                class="ui-input ui-textarea font-mono text-xs"
                errors={if(@sample_error, do: [@sample_error], else: [])}
                hint="Edit values to preview edge cases. Not saved; Save validates against the catalog's declared variables."
              />
            </form>
          </.panel>
        </div>
      </div>

      <.confirm_dialog
        :if={@confirm_reset}
        id="reset-template-dialog"
        title="Reset to default"
        confirm_label="Reset to default"
        on_confirm={JS.push("reset")}
        on_cancel="cancel_reset"
      >
        <strong>{@template.label}</strong>
        will use the built-in default again, and this override is deleted.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end
end
