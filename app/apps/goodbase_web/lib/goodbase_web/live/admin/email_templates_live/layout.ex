defmodule GoodBaseWeb.Admin.EmailTemplatesLive.Layout do
  @moduledoc """
  Edits the HTML layout every HTML email is wrapped in
  (`GoodBase.EmailTemplates.Layout`), beside a preview of the log-in link
  email in it. Saving a layout equal to the default deletes the override.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.EmailTemplates
  alias GoodBase.EmailTemplates.Layout

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: "Email layout", confirm_reset: false)
     |> load(EmailTemplates.get_layout())}
  end

  defp load(socket, override) do
    socket
    |> assign(:override, override)
    |> update_form(%{"html_body" => EmailTemplates.layout_source(override)})
  end

  # The form shows the params: the changeset turns a source equal to the
  # default into nil, which would empty the field.
  defp update_form(socket, params) do
    changeset = EmailTemplates.change_layout(socket.assigns.override, params)

    assign(socket,
      changeset: changeset,
      form: to_form(params, as: :layout, errors: changeset.errors),
      preview: EmailTemplates.preview_layout(changeset)
    )
  end

  @impl true
  def handle_event("validate", %{"layout" => %{} = params}, socket),
    do: {:noreply, update_form(socket, take_source(params))}

  def handle_event("save", %{"layout" => %{} = params}, socket) do
    case EmailTemplates.save_layout(take_source(params), socket.assigns.current_scope.user) do
      {:ok, override} ->
        message = if override, do: "Saved.", else: "Saved. HTML emails use the default layout."

        {:noreply, socket |> load(override) |> clear_flash(:error) |> put_flash(:info, message)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply,
         socket
         |> update_form(take_source(params))
         |> put_flash(:error, "Not saved. Fix the error under the field.")}
    end
  end

  def handle_event("send_test", _params, socket) do
    %{changeset: changeset, current_scope: scope} = socket.assigns

    case EmailTemplates.send_layout_test(changeset, scope.user) do
      {:ok, _email} -> {:noreply, put_flash(socket, :info, "Test sent to #{scope.user.email}.")}
      {:error, _reason} -> {:noreply, put_flash(socket, :error, "The mailer refused the test.")}
    end
  end

  def handle_event("ask_reset", _params, socket),
    do: {:noreply, assign(socket, :confirm_reset, socket.assigns.override != nil)}

  def handle_event("cancel_reset", _params, socket),
    do: {:noreply, assign(socket, :confirm_reset, false)}

  def handle_event("reset", _params, socket) do
    :ok = EmailTemplates.reset(Layout.key())

    {:noreply,
     socket
     |> assign(:confirm_reset, false)
     |> load(nil)
     |> put_flash(:info, "Reset. HTML emails use the default layout.")}
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp take_source(params) do
    value = params["html_body"]
    %{"html_body" => if(is_binary(value), do: value, else: "")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Email layout"
      active={:email_templates}
    >
      <:actions>
        <.button
          id="email-layout-back"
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
          <span class="text-base font-medium">HTML layout</span>
          <.status_badge
            id="email-layout-status"
            kind={if(@override, do: "primary", else: "neutral")}
          >
            {if @override, do: "Customized", else: "Default"}
          </.status_badge>
        </p>
        <p class="text-sm text-muted">
          Wraps the HTML body of every email.
          <.tag>{"{{ content }}"}</.tag>
          is the email's HTML body and
          <.tag>{"{{ subject }}"}</.tag>
          its subject. Text emails do not use it.
        </p>
      </div>

      <.notice
        :if={@override && @override.last_fallback_at}
        id="email-layout-fallback-notice"
        kind="warning"
      >
        On {Calendar.strftime(@override.last_fallback_at, "%Y-%m-%d %H:%M")} UTC the layout
        failed to render ({@override.last_fallback_code}), and the email used the default
        layout instead. Saving clears this.
      </.notice>

      <div class="grid gap-6 lg:grid-cols-2">
        <.form
          for={@form}
          id="email-layout-form"
          phx-change="validate"
          phx-submit="save"
          class="min-w-0"
        >
          <.input
            field={@form[:html_body]}
            type="textarea"
            label="Layout HTML"
            rows="24"
            phx-debounce="300"
            class="ui-input ui-textarea font-mono text-xs"
          />
          <p class="mb-4 text-xs text-muted">
            The subject is escaped; the content is inserted as it is. The notification
            footer goes before <code>&lt;/body&gt;</code>.
          </p>

          <.form_actions>
            <.button id="save-email-layout" variant="primary" phx-disable-with="Saving...">
              Save
            </.button>
            <.button
              id="send-test-email-layout"
              type="button"
              phx-click="send_test"
              phx-disable-with="Sending..."
              icon="hero-paper-airplane-mini"
            >
              Send test to me
            </.button>
            <.button
              :if={@override}
              id="reset-email-layout"
              type="button"
              variant="ghost"
              phx-click="ask_reset"
              icon="hero-arrow-uturn-left-mini"
            >
              Reset to default
            </.button>
          </.form_actions>
        </.form>

        <.panel id="email-layout-preview" title="Preview" icon="hero-eye" class="min-w-0">
          <div class="space-y-3">
            <iframe
              id="email-layout-preview-html"
              title="HTML preview"
              sandbox=""
              srcdoc={@preview.html_body}
              class="email-preview-frame"
            ></iframe>
            <p class="text-xs text-muted">
              The log-in link email with sample values, in this layout. While the layout
              has an error, the preview shows the default.
            </p>
          </div>
        </.panel>
      </div>

      <.confirm_dialog
        :if={@confirm_reset}
        id="reset-email-layout-dialog"
        title="Reset to default"
        confirm_label="Reset to default"
        on_confirm={JS.push("reset")}
        on_cancel="cancel_reset"
      >
        Every HTML email will use the built-in layout again, and this override is deleted.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end
end
