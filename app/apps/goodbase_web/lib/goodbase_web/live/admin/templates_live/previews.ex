defmodule GoodBaseWeb.Admin.TemplatesLive.Previews do
  @moduledoc """
  Kind-specific preview and index-panel function components for `/admin/templates`.

  Built-in template kinds in `apps/goodbase` point here via `{__MODULE__, fun}`
  MFA tuples so `apps/goodbase` stays independent of `apps/goodbase_web`.
  """
  use GoodBaseWeb, :html

  alias GoodBase.EmailTemplates
  alias GoodBase.Templates.SMS

  @doc """
  Renders the installation-wide HTML email layout panel shown above the
  templates table on `/admin/templates` when viewing all templates or emails.
  """
  attr :email_layout, :any, default: nil

  def email_layout_panel(assigns) do
    assigns =
      assign_new(assigns, :resolved_layout, fn ->
        assigns.email_layout || EmailTemplates.get_layout()
      end)

    ~H"""
    <.panel id="email-layout" title="Layout" icon="hero-rectangle-group">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <p class="text-sm">
          <.text_link id="email-layout-link" navigate={~p"/admin/templates/layout"}>
            HTML layout
          </.text_link>
          <span class="text-muted">
            wraps the HTML body of every email: your logo, colors and footer go here.
          </span>
        </p>
        <div class="flex gap-1">
          <.status_badge
            id="email-layout-status"
            kind={if(@resolved_layout, do: "primary", else: "neutral")}
          >
            {if @resolved_layout, do: "Customized", else: "Default"}
          </.status_badge>
          <.status_badge
            :if={@resolved_layout && @resolved_layout.last_fallback_at}
            id="email-layout-fallback"
            kind="error"
          >
            Fell back
          </.status_badge>
        </div>
      </div>
    </.panel>
    """
  end

  @doc """
  Preview panel body for `"email"` templates: rendered subject, sandboxed HTML
  iframe, and plain-text tab.
  """
  attr :template, :any, required: true
  attr :kind, :any, required: true
  attr :preview, :map, required: true
  attr :changeset, :any, default: nil

  def email_preview(assigns) do
    ~H"""
    <div class="space-y-3">
      <.list>
        <:item title="Subject">
          <span id="template-preview-subject">{@preview.subject}</span>
        </:item>
      </.list>
      <.tabs id="template-preview-tabs" label="Preview format">
        <:tab :if={@preview.html_body} id="html" label="HTML">
          <iframe
            id="template-preview-html"
            title="HTML preview"
            sandbox=""
            srcdoc={@preview.html_body}
            class="email-preview-frame"
          ></iframe>
        </:tab>
        <:tab id="text" label="Text">
          <.code_block class="code-block-wrap" id="template-preview-text">
            <:source>{@preview.text_body}</:source>
          </.code_block>
        </:tab>
      </.tabs>
      <p class="text-xs text-muted">
        Rendered with the preview values below, in the saved layout. Parts with errors show their
        default.
      </p>
    </div>
    """
  end

  @doc """
  Preview panel body for `"sms"` templates: message bubble plus GSM-7/UCS-2
  encoding and segment metrics.
  """
  attr :template, :any, required: true
  attr :kind, :any, required: true
  attr :preview, :map, required: true
  attr :changeset, :any, default: nil

  def sms_preview(assigns) do
    body = assigns.preview[:body] || ""
    assigns = assign(assigns, body: body, analysis: SMS.analyze(body))

    ~H"""
    <div class="space-y-4">
      <div class="template-preview-surface">
        <.bubble id="template-preview-sms" variant="neutral">
          <span class="block whitespace-pre-wrap" phx-no-format>{@body}</span>
        </.bubble>
      </div>

      <.list>
        <:item title="Encoding">
          <.status_badge
            id="template-preview-sms-encoding"
            kind={if(@analysis.encoding == :ucs2, do: "error", else: "neutral")}
          >
            {encoding_label(@analysis.encoding)}
          </.status_badge>
        </:item>
        <:item title="Characters">
          <span id="template-preview-sms-length" class="font-mono text-xs tabular-nums">
            {length_label(@analysis)}
          </span>
        </:item>
        <:item title="Segments">
          <span id="template-preview-sms-segments" class="font-mono text-xs tabular-nums">
            {@analysis.segments} ({@analysis.remaining} remaining in segment)
          </span>
        </:item>
      </.list>

      <p class="text-xs text-muted">
        Rendered with the preview values below. Parts with errors show their default.
      </p>
    </div>
    """
  end

  @doc """
  Preview panel body for `"component"` templates: live rendered output (text,
  MDEx Markdown prose, or sanitized HTML) plus a sanitized HTML source tab.
  """
  attr :template, :any, required: true
  attr :kind, :any, required: true
  attr :preview, :map, required: true
  attr :changeset, :any, default: nil

  def component_preview(assigns) do
    format = assigns.preview[:format] || :text
    html = assigns.preview[:html] || ""
    body = assigns.preview[:body] || ""
    blank? = if format == :text, do: String.trim(body) == "", else: String.trim(html) == ""
    assigns = assign(assigns, format: format, html: html, body: body, blank?: blank?)

    ~H"""
    <div class="space-y-3">
      <%= if @format == :text do %>
        <div
          :if={not @blank?}
          id="template-preview-component"
          class="template-preview-surface whitespace-pre-wrap"
          phx-no-format
        >{@body}</div>
        <p :if={@blank?} id="template-preview-component-blank" class="text-xs text-muted">
          Renders blank (hidden when hide_when_blank is true).
        </p>
      <% else %>
        <.tabs id="template-preview-tabs" label="Preview format">
          <:tab id="rendered" label="Rendered">
            <div
              :if={not @blank?}
              id="template-preview-component"
              class={["template-preview-surface", @format == :markdown && "template-prose"]}
            >
              {raw(@html)}
            </div>
            <p :if={@blank?} id="template-preview-component-blank" class="text-xs text-muted">
              Renders blank (hidden when hide_when_blank is true).
            </p>
          </:tab>
          <:tab id="html" label="Sanitized HTML">
            <.code_block class="code-block-wrap" id="template-preview-html-source">
              <:source>{@html}</:source>
            </.code_block>
          </:tab>
        </.tabs>
      <% end %>
      <p class="text-xs text-muted">
        Rendered with the preview values below{if @format != :text,
          do: " and sanitized with HtmlSanitizeEx"}. Parts with errors show their default.
      </p>
    </div>
    """
  end

  @doc """
  Fallback preview panel body for custom template kinds that do not provide a
  custom `preview_component/0`.
  """
  attr :template, :any, required: true
  attr :kind, :any, required: true
  attr :preview, :map, required: true
  attr :changeset, :any, default: nil

  def default_preview(assigns) do
    assigns = assign(assigns, :parts, assigns.kind.parts(assigns.template))

    ~H"""
    <div class="space-y-3" id="template-preview-default">
      <.code_block
        :for={part <- @parts}
        id={"template-preview-part-#{part.name}"}
        title={part.label}
        class="code-block-wrap"
      >
        <:source>{to_string(Map.get(@preview, part.name) || "")}</:source>
      </.code_block>
      <p class="text-xs text-muted">
        Rendered with the preview values below. Parts with errors show their default.
      </p>
    </div>
    """
  end

  defp encoding_label(:gsm7), do: "GSM-7"
  defp encoding_label(:ucs2), do: "UCS-2"

  defp length_label(%{encoding: :gsm7, length: len}), do: "#{len} septets"
  defp length_label(%{encoding: :ucs2, length: len}), do: "#{len} code units"
end
