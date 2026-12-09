defmodule GoodBaseWeb.Admin.EmailTemplatesLive.Edit do
  @moduledoc """
  Edits one email template's override: its Liquid subject, text body and
  HTML body, beside the variables the email gets and a preview rendered
  with the template's sample on every change.

  Each part starts from the override's source or, without one, the
  built-in default. Saving a part equal to its default stores nothing for
  it; saving every part equal deletes the override. "Send test to me"
  emails the preview to the signed-in superadmin. An unknown key answers 404.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.EmailTemplates
  alias GoodBase.EmailTemplates.Template

  @impl true
  def mount(%{"key" => key}, _session, socket) do
    case EmailTemplates.get(key) do
      {:ok, template, override} ->
        {:ok,
         socket
         |> assign(page_title: template.label, template: template, confirm_reset: false)
         |> load(override)}

      {:error, :not_found} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  defp load(socket, override) do
    params =
      EmailTemplates.sources(socket.assigns.template, override)
      |> Map.new(fn {part, source} -> {to_string(part), source} end)

    socket |> assign(:override, override) |> update_form(params)
  end

  defp update_form(socket, params) do
    %{template: template, override: override} = socket.assigns
    changeset = EmailTemplates.change(template, override, params)

    # The form shows the params: the changeset turns a part equal to its
    # default into nil, which would empty the field.
    assign(socket,
      params: params,
      changeset: changeset,
      form: to_form(params, as: :template, errors: changeset.errors),
      preview: EmailTemplates.preview(template, changeset)
    )
  end

  @impl true
  def handle_event("validate", %{"template" => %{} = params}, socket) do
    {:noreply, update_form(socket, take_parts(params))}
  end

  def handle_event("save", %{"template" => %{} = params}, socket) do
    %{template: template, current_scope: scope} = socket.assigns

    case EmailTemplates.save(template.key, take_parts(params), scope.user) do
      {:ok, override} ->
        message = if override, do: "Saved.", else: "Saved. This email uses its defaults."
        {:noreply, socket |> load(override) |> clear_flash(:error) |> put_flash(:info, message)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply,
         socket
         |> update_form(take_parts(params))
         |> put_flash(:error, "Not saved. Fix the errors under the fields.")}
    end
  end

  def handle_event("send_test", _params, socket) do
    %{template: template, changeset: changeset, current_scope: scope} = socket.assigns

    case EmailTemplates.send_test(template, changeset, scope.user) do
      {:ok, _email} ->
        {:noreply, put_flash(socket, :info, "Test sent to #{scope.user.email}.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "The mailer refused the test. Check its settings.")}
    end
  end

  def handle_event("ask_reset", _params, socket),
    do: {:noreply, assign(socket, :confirm_reset, socket.assigns.override != nil)}

  def handle_event("cancel_reset", _params, socket),
    do: {:noreply, assign(socket, :confirm_reset, false)}

  def handle_event("reset", _params, socket) do
    :ok = EmailTemplates.reset(socket.assigns.template.key)

    {:noreply,
     socket
     |> assign(:confirm_reset, false)
     |> load(nil)
     |> put_flash(:info, "Reset. This email uses its defaults.")}
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp take_parts(params) do
    Map.new(Template.parts(), fn part ->
      key = to_string(part)
      value = params[key]
      {key, if(is_binary(value), do: value, else: "")}
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Email template"
      active={:email_templates}
    >
      <:actions>
        <.button
          id="email-template-back"
          navigate={~p"/admin/email-templates"}
          variant="ghost"
          size="sm"
          icon="hero-arrow-left-mini"
        >
          All templates
        </.button>
      </:actions>

      <div class="space-y-1">
        <p class="flex flex-wrap items-center gap-3">
          <span id="email-template-label" class="text-base font-medium">{@template.label}</span>
          <.tag>{@template.key}</.tag>
          <.status_badge
            id="email-template-status"
            kind={if(@override, do: "primary", else: "neutral")}
          >
            {if @override, do: "Customized", else: "Default"}
          </.status_badge>
        </p>
        <p class="text-sm text-muted">{@template.description}</p>
      </div>

      <.notice
        :if={@override && @override.last_fallback_at}
        id="email-template-fallback-notice"
        kind="warning"
      >
        On {Calendar.strftime(@override.last_fallback_at, "%Y-%m-%d %H:%M")} UTC the {part_label(
          @override.last_fallback_part
        )} failed to render ({@override.last_fallback_code}),
        and the email used the default instead. Saving clears this.
      </.notice>

      <div class="grid gap-6 lg:grid-cols-2">
        <.form
          for={@form}
          id="email-template-form"
          phx-change="validate"
          phx-submit="save"
          class="min-w-0"
        >
          <.input
            field={@form[:subject]}
            label="Subject"
            autocomplete="off"
            phx-debounce="300"
            class="ui-input font-mono text-xs"
          />
          <.input
            field={@form[:text_body]}
            type="textarea"
            label="Text body"
            rows="14"
            phx-debounce="300"
            class="ui-input ui-textarea font-mono text-xs"
          />
          <.input
            field={@form[:html_body]}
            type="textarea"
            label="HTML body"
            rows="14"
            phx-debounce="300"
            class="ui-input ui-textarea font-mono text-xs"
          />
          <p class="mb-4 text-xs text-muted">
            Variables are escaped in the HTML body, which is a fragment placed in the <.text_link
              id="email-template-layout-link"
              navigate={~p"/admin/email-templates/layout"}
            >
              HTML layout
            </.text_link>. A part left blank or equal to the default follows the default.
          </p>

          <.form_actions>
            <.button id="save-email-template" variant="primary" phx-disable-with="Saving...">
              Save
            </.button>
            <.button
              id="send-test-email-template"
              type="button"
              phx-click="send_test"
              phx-disable-with="Sending..."
              icon="hero-paper-airplane-mini"
            >
              Send test to me
            </.button>
            <.button
              :if={@override}
              id="reset-email-template"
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
          <.panel id="email-template-preview" title="Preview" icon="hero-eye">
            <div class="space-y-3">
              <.list>
                <:item title="Subject">
                  <span id="email-template-preview-subject">{@preview.subject}</span>
                </:item>
              </.list>
              <.tabs id="email-template-preview-tabs" label="Preview format">
                <:tab :if={@preview.html_body} id="html" label="HTML">
                  <iframe
                    id="email-template-preview-html"
                    title="HTML preview"
                    sandbox=""
                    srcdoc={@preview.html_body}
                    class="email-preview-frame"
                  ></iframe>
                </:tab>
                <:tab id="text" label="Text">
                  <.code_block class="code-block-wrap" id="email-template-preview-text">
                    <:source>{@preview.text_body}</:source>
                  </.code_block>
                </:tab>
              </.tabs>
              <p class="text-xs text-muted">
                Rendered with the sample values below, in the saved layout. Parts with errors
                show their default.
              </p>
            </div>
          </.panel>

          <.code_block title="Variables (sample values)" id="email-template-variables">
            <:source>{Jason.encode!(@template.sample, pretty: true)}</:source>
          </.code_block>
        </div>
      </div>

      <.confirm_dialog
        :if={@confirm_reset}
        id="reset-email-template-dialog"
        title="Reset to default"
        confirm_label="Reset to default"
        on_confirm={JS.push("reset")}
        on_cancel="cancel_reset"
      >
        <strong>{@template.label}</strong>
        emails will use the built-in wording again, and this override is deleted.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end

  defp part_label("subject"), do: "subject"
  defp part_label("text_body"), do: "text body"
  defp part_label("html_body"), do: "HTML body"
  defp part_label(other), do: other
end
