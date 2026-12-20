defmodule GoodBase.Templates.Kinds.Email do
  @moduledoc """
  Built-in `"email"` template kind: `subject`, `text_body`, and optional
  `html_body` wrapped in the installation's HTML email layout
  (`GoodBase.EmailTemplates.Layout`).
  """
  use GoodBase.Templates.Kind

  alias GoodBase.EmailTemplates
  alias GoodBase.EmailTemplates.Layout
  alias GoodBase.Templates
  alias GoodBase.Templates.{Override, Part}

  @impl true
  def key, do: "email"

  @impl true
  def label, do: "Email"

  @impl true
  def plural_label, do: "Emails"

  @impl true
  def description,
    do: "Transactional and notification emails with subject, plain text, and optional HTML."

  @impl true
  def icon, do: "hero-envelope"

  @impl true
  def parts(_template) do
    [
      %Part{
        name: :subject,
        label: "Subject",
        input: :text,
        required: true,
        max_length: 1_000,
        escape: :none,
        validate: &__MODULE__.validate_subject/1
      },
      %Part{
        name: :text_body,
        label: "Text body",
        input: :textarea,
        rows: 14,
        required: true,
        max_length: 100_000,
        escape: :none
      },
      %Part{
        name: :html_body,
        label: "HTML body",
        input: :textarea,
        rows: 14,
        required: false,
        max_length: 100_000,
        escape: :html,
        help: "Variables are HTML-escaped. This fragment is wrapped in the HTML email layout."
      }
    ]
  end

  @impl true
  def post_render(_template, %{html_body: nil} = parts, _opts), do: {parts, []}

  def post_render(_template, parts, opts) do
    if Keyword.get(opts, :preview, false) do
      layout_override = Keyword.get_lazy(opts, :layout_override, &EmailTemplates.get_layout/0)
      {wrapped, _fallbacks} = wrap_html(parts, layout_override, nil)
      {wrapped, []}
    else
      %{override: layout_override, parsed: parsed_parts} =
        Templates.fetch_override_entry(Layout.key())

      {wrapped, fallbacks} = wrap_html(parts, layout_override, parsed_parts["html_body"])
      Templates.record_fallbacks(layout_override, Layout.key(), "email", fallbacks)
      {wrapped, []}
    end
  end

  @impl true
  def preview_component, do: {GoodBaseWeb.Admin.TemplatesLive.Previews, :email_preview}

  @impl true
  def index_panel_component, do: {GoodBaseWeb.Admin.TemplatesLive.Previews, :email_layout_panel}

  @impl true
  def test_action do
    %{
      label: "Send test to me",
      run: fn _template, rendered, user ->
        case EmailTemplates.send_rendered_test(rendered, user) do
          {:ok, _email} -> {:ok, "Test sent to #{user.email}."}
          {:error, _reason} -> {:error, "The mailer refused the test. Check its settings."}
        end
      end
    }
  end

  @doc "Collapses whitespace to a single line and rejects blank email subjects."
  @spec validate_subject(String.t()) :: {:ok, String.t()} | {:error, :blank, String.t()}
  def validate_subject(output) when is_binary(output) do
    case output |> String.replace(~r/\s+/u, " ") |> String.trim() do
      "" -> {:error, :blank, "renders blank"}
      subject -> {:ok, subject}
    end
  end

  @doc """
  Wraps rendered email `parts` with `layout_override` (falling back to the
  default HTML email layout when unconfigured or on render error).
  """
  @spec wrap_html(map(), Override.t() | nil, term()) :: {map(), [{atom(), atom()}]}
  def wrap_html(%{html_body: nil} = parts, _layout_override, _parsed), do: {parts, []}

  def wrap_html(parts, layout_override, parsed_layout) do
    source = Override.part(layout_override, :html_body)

    rendered =
      cond do
        is_nil(source) ->
          nil

        match?({:ok, %Solid.Template{}}, parsed_layout) ->
          {:ok, ast} = parsed_layout
          Layout.render_parsed(ast, parts.html_body, parts.subject)

        match?({:error, _, _}, parsed_layout) ->
          parsed_layout

        true ->
          Layout.render(source, parts.html_body, parts.subject)
      end

    case rendered do
      {:ok, html} ->
        {%{parts | html_body: html}, []}

      failed ->
        {:ok, html} = render_default_layout(parts.html_body, parts.subject)
        fallbacks = if failed, do: [{:html_body, elem(failed, 1)}], else: []
        {%{parts | html_body: html}, fallbacks}
    end
  end

  defp render_default_layout(html_body, subject) do
    case Templates.fetch_default_ast(Layout.key(), :html_body, Layout.default()) do
      {:ok, ast} -> Layout.render_parsed(ast, html_body, subject)
      {:error, _code, _msg} -> Layout.render(Layout.default(), html_body, subject)
    end
  end
end
