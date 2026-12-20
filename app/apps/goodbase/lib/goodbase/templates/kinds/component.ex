defmodule GoodBase.Templates.Kinds.Component do
  @moduledoc """
  Built-in `"component"` template kind for rendering editable blocks directly
  inside Phoenix views and LiveViews via `<.template_block>`.

  Each component template declares its output format in `meta`:

    * `%{format: :text}` — plain text rendered safely by HEEx (no `raw/1`).
    * `%{format: :markdown}` — Markdown rendered via `MDEx` (GFM extensions,
      raw HTML disabled) and scrubbed with `GoodBase.Templates.HTMLSanitizer`.
    * `%{format: :html}` — HTML with Liquid variables HTML-escaped and the
      rendered markup scrubbed with `GoodBase.Templates.HTMLSanitizer`.

  An `:html` component may set `meta: %{format: :html, supports_slot: true}`
  and include `"content"` in `sample` so callers can pass an `inner_block`
  slot to `<.template_block>`.

  An optional custom `HtmlSanitizeEx` scrubber can be configured globally via
  `config :goodbase, GoodBase.Templates.Kinds.Component, scrubber: MyScrubber`
  or per template in `meta: %{scrubber: MyScrubber}`.
  """
  use GoodBase.Templates.Kind

  alias GoodBase.Templates.{HTMLSanitizer, Part, Template}

  @formats [:html, :markdown, :text]

  @mdex_opts [
    extension: [
      strikethrough: true,
      table: true,
      autolink: true,
      tasklist: true
    ],
    render: [
      unsafe: false
    ]
  ]

  @impl true
  def key, do: "component"

  @impl true
  def label, do: "Component"

  @impl true
  def plural_label, do: "Components"

  @impl true
  def description, do: "Reusable HTML, Markdown, or text blocks rendered inside views."

  @impl true
  def icon, do: "hero-code-bracket"

  @impl true
  def parts(%Template{} = template) do
    format = format(template)

    [
      %Part{
        name: :body,
        label: part_label(format),
        input: :textarea,
        rows: 14,
        required: true,
        max_length: 100_000,
        escape: if(format == :html, do: :html, else: :none),
        help: part_help(format, supports_slot?(template))
      }
    ]
  end

  @impl true
  def validate_template(%Template{meta: meta, sample: sample}) do
    format = Map.get(meta, :format)
    supports_slot? = Map.get(meta, :supports_slot, false)
    scrubber = Map.get(meta, :scrubber)

    with :ok <- validate_format(format),
         :ok <- validate_slot(supports_slot?, format, sample) do
      validate_scrubber(scrubber)
    end
  end

  defp validate_format(format) when format in @formats, do: :ok

  defp validate_format(_other),
    do: {:error, "component template meta.format must be one of #{inspect(@formats)}"}

  defp validate_slot(false, _format, _sample), do: :ok

  defp validate_slot(true, format, _sample) when format != :html,
    do: {:error, "component template meta.supports_slot is only supported for :html format"}

  defp validate_slot(true, :html, sample) do
    if is_binary(Map.get(sample, "content")) do
      :ok
    else
      {:error,
       ~s(component template with supports_slot: true must include a string "content" key in sample)}
    end
  end

  defp validate_slot(_non_bool, _format, _sample),
    do: {:error, "component template meta.supports_slot must be a boolean"}

  defp validate_scrubber(nil), do: :ok

  defp validate_scrubber(scrubber) do
    if valid_scrubber?(scrubber) do
      :ok
    else
      {:error, "component template meta.scrubber must be a loaded HtmlSanitizeEx scrubber module"}
    end
  end

  @impl true
  def post_render(%Template{} = template, %{body: body} = parts, _opts) do
    format = format(template)
    scrubber = scrubber_for(template)

    rendered =
      case format do
        :text ->
          Map.put(parts, :format, :text)

        :markdown ->
          html =
            body
            |> render_markdown()
            |> HTMLSanitizer.sanitize(scrubber)

          parts
          |> Map.put(:html, html)
          |> Map.put(:format, :markdown)

        :html ->
          html = HTMLSanitizer.sanitize(body, scrubber)

          parts
          |> Map.put(:html, html)
          |> Map.put(:format, :html)
      end

    {rendered, []}
  end

  @impl true
  def preview_component, do: {GoodBaseWeb.Admin.TemplatesLive.Previews, :component_preview}

  @doc "Returns the component template's configured format (`:html`, `:markdown`, or `:text`)."
  @spec format(Template.t()) :: :html | :markdown | :text
  def format(%Template{meta: meta}), do: Map.get(meta, :format, :text)

  @doc "Whether the component template accepts an `inner_block` slot as `{{ content }}`."
  @impl true
  @spec supports_slot?(Template.t()) :: boolean()
  def supports_slot?(%Template{meta: meta}), do: Map.get(meta, :supports_slot, false) == true

  defp render_markdown(""), do: ""

  defp render_markdown(markdown) do
    config = Application.get_env(:goodbase, __MODULE__, [])

    opts =
      Keyword.merge(@mdex_opts, Keyword.get(config, :mdex_opts, []), fn _, base, overrides ->
        Keyword.merge(base, overrides)
      end)

    case MDEx.to_html(markdown, opts) do
      {:ok, html} -> html
      {:error, _reason} -> ""
    end
  end

  defp scrubber_for(%Template{meta: meta}) do
    Map.get(meta, :scrubber) ||
      :goodbase
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:scrubber, HTMLSanitizer)
  end

  defp valid_scrubber?(mod) when is_atom(mod) do
    match?({:module, _}, Code.ensure_loaded(mod)) and function_exported?(mod, :scrub, 1)
  end

  defp valid_scrubber?(_other), do: false

  defp part_label(:html), do: "HTML template"
  defp part_label(:markdown), do: "Markdown template"
  defp part_label(:text), do: "Text template"

  defp part_help(:html, true) do
    "Variables are HTML-escaped and output is sanitized (scripts, iframes, and event handlers are removed). Output {{ content }} where child markup belongs. Blank output hides the component."
  end

  defp part_help(:html, false) do
    "Variables are HTML-escaped and output is sanitized (scripts, iframes, and event handlers are removed). Blank output hides the component."
  end

  defp part_help(:markdown, _slot?) do
    "GitHub-flavored Markdown rendered with MDEx and sanitized for safe display. Blank output hides the component."
  end

  defp part_help(:text, _slot?) do
    "Plain text rendered escaped inside the view. Blank output hides the component."
  end
end
