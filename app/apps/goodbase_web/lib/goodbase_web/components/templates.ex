defmodule GoodBaseWeb.Components.Templates do
  @moduledoc """
  View components for rendering `GoodBase.Templates` blocks inside Phoenix
  templates and LiveViews.

  Imported in `GoodBaseWeb.html_helpers/0` so every template and LiveView can
  use `<.template_block>`.
  """
  use Phoenix.Component

  import Phoenix.HTML, only: [raw: 1]

  alias GoodBase.Templates
  alias GoodBase.Templates.Catalog
  alias GoodBase.Templates.Kinds.Component, as: ComponentKind

  @doc """
  Renders a registered template directly in a Phoenix view or LiveView.

  Intended for `"component"` templates (with `meta: %{format: :html | :markdown | :text}`),
  though any kind that returns a `:body` part renders safely as escaped text.

  ## Formats

    * `:text` — renders plain text escaped by HEEx (no `raw/1`).
    * `:markdown` — renders MDEx-compiled, `HtmlSanitizeEx`-scrubbed HTML wrapped
      in `.template-prose`.
    * `:html` — renders `HtmlSanitizeEx`-scrubbed HTML. When the template sets
      `meta: %{format: :html, supports_slot: true}` and an inner block is given,
      the inner block is inserted where `{{ content }}` appears so LiveView diff
      tracking and `phx-*` bindings in the caller's slot keep working.

  When `hide_when_blank` is `true` (the default), nothing is rendered if the
  resolved template output is blank.

  ## Examples

      <.template_block key="marketing:hero_banner" variables={%{"name" => @user.name}} />

      <.template_block key="billing:promo_frame" variables={%{"headline" => "Upgrade"}}>
        <.button phx-click="upgrade">Upgrade now</.button>
      </.template_block>
  """
  attr :key, :string,
    required: true,
    doc: "registered template key in `GoodBase.Templates.Catalog`"

  attr :variables, :map, default: %{}, doc: "string-keyed variables passed to Liquid"

  attr :hide_when_blank, :boolean,
    default: true,
    doc: "when true, renders nothing if the rendered template is blank"

  attr :class, :any, default: nil
  attr :rest, :global

  slot :inner_block

  def template_block(assigns) do
    assigns = assign(assigns, :block, resolve_block(assigns))

    ~H"""
    <%= case @block do %>
      <% :hidden -> %>
      <% {:text, text} -> %>
        <div class={@class} {@rest}>{text}</div>
      <% {:markdown, html} -> %>
        <div class={["template-prose", @class]} {@rest}>{raw(html)}</div>
      <% {:html, html} -> %>
        <div class={@class} {@rest}>{raw(html)}</div>
      <% {:slotted_html, segments} -> %>
        <div class={@class} {@rest} phx-no-format><%= for {segment, idx} <- Enum.with_index(segments) do %><%= if idx > 0 do %>{render_slot(@inner_block)}<% end %>{raw(segment)}<% end %></div>
    <% end %>
    """
  end

  defp resolve_block(%{key: key, variables: variables, hide_when_blank: hide?, inner_block: slot}) do
    template = Catalog.fetch!(key)
    component? = template.kind == ComponentKind.key()

    kind = Catalog.fetch_kind!(template.kind)

    if slot != [] and function_exported?(kind, :supports_slot?, 1) and
         kind.supports_slot?(template) do
      render_slotted(key, variables, hide?)
    else
      render_standard(key, component?, variables, hide?)
    end
  end

  defp render_slotted(key, variables, hide?) do
    marker = "__GB_SLOT_#{:crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)}__"
    %{html: html} = Templates.render(key, variables, slot_marker: marker)

    if hide? and blank?(html) do
      :hidden
    else
      case String.split(html, marker) do
        [only_html] -> {:html, only_html}
        segments -> {:slotted_html, segments}
      end
    end
  end

  defp render_standard(key, component?, variables, hide?) do
    key
    |> Templates.render(variables)
    |> classify_output(component?, hide?)
  end

  defp classify_output(%{format: :markdown, html: html}, true, hide?),
    do: maybe_hide(:markdown, html, hide?)

  defp classify_output(%{format: :html, html: html}, true, hide?),
    do: maybe_hide(:html, html, hide?)

  defp classify_output(%{format: :text, body: body}, _component?, hide?),
    do: maybe_hide(:text, body, hide?)

  defp classify_output(%{body: body}, _component?, hide?) when is_binary(body),
    do: maybe_hide(:text, body, hide?)

  defp classify_output(_other, _component?, _hide?), do: :hidden

  defp maybe_hide(tag, value, true) do
    if blank?(value), do: :hidden, else: {tag, value}
  end

  defp maybe_hide(tag, value, false), do: {tag, value}

  defp blank?(text) when is_binary(text), do: String.trim(text) == ""
  defp blank?(_other), do: true
end
