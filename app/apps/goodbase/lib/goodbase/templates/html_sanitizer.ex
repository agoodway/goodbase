defmodule GoodBase.Templates.HTMLSanitizer do
  @moduledoc """
  Default `HtmlSanitizeEx` scrubber for `"component"` templates (`:html` and
  `:markdown` formats).

  Uses a strict allowlist of semantic HTML5 elements and safe attributes
  (`class`, `id`, `title`, `role`, `aria-label`, `aria-hidden`, `dir`, `lang`,
  plus URI-checked `a[href]` and `img[src]`). Strips `<script>`, `<style>`,
  `<iframe>`, `<object>`, `<embed>`, `<noscript>` (including their inner text),
  `<form>` / `<input>` / `<button>`, all `on*` event handlers, all `phx-*`
  LiveView bindings, and unsafe URI schemes (`javascript:`, `data:`).
  """

  @before_compile HtmlSanitizeEx.ScrubberCompiler
  @behaviour HtmlSanitizeEx.Scrubber

  require HtmlSanitizeEx.Scrubber.Meta
  import HtmlSanitizeEx.Scrubber.Meta

  remove_cdata_sections_before_scrub()

  @common_attrs ["class", "id", "title", "role", "aria-label", "aria-hidden", "dir", "lang"]
  @a_attrs @common_attrs ++ ["name", "rel", "target"]
  @img_attrs @common_attrs ++ ["alt", "width", "height", "loading"]
  @td_attrs @common_attrs ++ ["colspan", "rowspan", "headers"]
  @th_attrs @common_attrs ++ ["colspan", "rowspan", "scope", "abbr"]
  @time_attrs @common_attrs ++ ["datetime"]
  @details_attrs @common_attrs ++ ["open"]

  # Drop HTML comments and dangerous element subtrees completely so comment text
  # (such as MDEx's <!-- raw HTML omitted -->) and script/style source text are
  # never leaked onto the page.
  @doc false
  def scrub({:comment, _children}), do: ""
  def scrub({"script", _attributes, _children}), do: ""
  def scrub({"style", _attributes, _children}), do: ""
  def scrub({"iframe", _attributes, _children}), do: ""
  def scrub({"object", _attributes, _children}), do: ""
  def scrub({"embed", _attributes, _children}), do: ""
  def scrub({"noscript", _attributes, _children}), do: ""

  @a_schemes ~w(http https mailto tel)
  @img_schemes ~w(http https)
  @control_chars ~r/[\x00-\x1F\x7F]/
  @explicit_scheme ~r/\A([a-zA-Z][a-zA-Z0-9+.-]*):/

  allow_tag_with_these_attributes "a", @a_attrs do
    {"href", uri} -> scrub_uri("href", uri, @a_schemes)
  end

  allow_tag_with_these_attributes "img", @img_attrs do
    {"src", uri} -> scrub_uri("src", uri, @img_schemes)
  end

  allow_tag_with_these_attributes("td", @td_attrs)
  allow_tag_with_these_attributes("th", @th_attrs)
  allow_tag_with_these_attributes("time", @time_attrs)
  allow_tag_with_these_attributes("details", @details_attrs)

  allow_tag_with_these_attributes("article", @common_attrs)
  allow_tag_with_these_attributes("aside", @common_attrs)
  allow_tag_with_these_attributes("b", @common_attrs)
  allow_tag_with_these_attributes("blockquote", @common_attrs)
  allow_tag_with_these_attributes("br", @common_attrs)
  allow_tag_with_these_attributes("caption", @common_attrs)
  allow_tag_with_these_attributes("code", @common_attrs)
  allow_tag_with_these_attributes("dd", @common_attrs)
  allow_tag_with_these_attributes("del", @common_attrs)
  allow_tag_with_these_attributes("div", @common_attrs)
  allow_tag_with_these_attributes("dl", @common_attrs)
  allow_tag_with_these_attributes("dt", @common_attrs)
  allow_tag_with_these_attributes("em", @common_attrs)
  allow_tag_with_these_attributes("figcaption", @common_attrs)
  allow_tag_with_these_attributes("figure", @common_attrs)
  allow_tag_with_these_attributes("footer", @common_attrs)
  allow_tag_with_these_attributes("h1", @common_attrs)
  allow_tag_with_these_attributes("h2", @common_attrs)
  allow_tag_with_these_attributes("h3", @common_attrs)
  allow_tag_with_these_attributes("h4", @common_attrs)
  allow_tag_with_these_attributes("h5", @common_attrs)
  allow_tag_with_these_attributes("h6", @common_attrs)
  allow_tag_with_these_attributes("header", @common_attrs)
  allow_tag_with_these_attributes("hr", @common_attrs)
  allow_tag_with_these_attributes("i", @common_attrs)
  allow_tag_with_these_attributes("ins", @common_attrs)
  allow_tag_with_these_attributes("kbd", @common_attrs)
  allow_tag_with_these_attributes("li", @common_attrs)
  allow_tag_with_these_attributes("main", @common_attrs)
  allow_tag_with_these_attributes("mark", @common_attrs)
  allow_tag_with_these_attributes("nav", @common_attrs)
  allow_tag_with_these_attributes("ol", @common_attrs)
  allow_tag_with_these_attributes("p", @common_attrs)
  allow_tag_with_these_attributes("pre", @common_attrs)
  allow_tag_with_these_attributes("q", @common_attrs)
  allow_tag_with_these_attributes("s", @common_attrs)
  allow_tag_with_these_attributes("samp", @common_attrs)
  allow_tag_with_these_attributes("section", @common_attrs)
  allow_tag_with_these_attributes("small", @common_attrs)
  allow_tag_with_these_attributes("span", @common_attrs)
  allow_tag_with_these_attributes("strong", @common_attrs)
  allow_tag_with_these_attributes("sub", @common_attrs)
  allow_tag_with_these_attributes("summary", @common_attrs)
  allow_tag_with_these_attributes("sup", @common_attrs)
  allow_tag_with_these_attributes("table", @common_attrs)
  allow_tag_with_these_attributes("tbody", @common_attrs)
  allow_tag_with_these_attributes("tfoot", @common_attrs)
  allow_tag_with_these_attributes("thead", @common_attrs)
  allow_tag_with_these_attributes("tr", @common_attrs)
  allow_tag_with_these_attributes("u", @common_attrs)
  allow_tag_with_these_attributes("ul", @common_attrs)

  @doc """
  Sanitizes `html` using `scrubber` (defaults to `GoodBase.Templates.HTMLSanitizer`).
  """
  @spec sanitize(String.t(), module()) :: String.t()
  def sanitize(html, scrubber \\ __MODULE__) when is_binary(html) and is_atom(scrubber) do
    HtmlSanitizeEx.Scrubber.scrub(html, scrubber)
  end

  defp scrub_uri(attr_name, uri, valid_schemes) when is_binary(uri) do
    if safe_uri?(uri, valid_schemes), do: {attr_name, uri}
  end

  defp scrub_uri(_attr_name, _uri, _valid_schemes), do: nil

  defp safe_uri?(uri, valid_schemes) do
    trimmed = String.trim(uri)

    cond do
      trimmed == "" ->
        false

      Regex.match?(@control_chars, uri) ->
        false

      String.starts_with?(trimmed, "//") or String.starts_with?(trimmed, "\\") ->
        false

      true ->
        case Regex.run(@explicit_scheme, trimmed) do
          [_, scheme] ->
            String.downcase(scheme) in valid_schemes

          nil ->
            safe_relative_uri?(trimmed)
        end
    end
  end

  defp safe_relative_uri?(uri) do
    case String.split(uri, ["/", "?", "#"], parts: 2) do
      ["" | _] -> true
      [prefix | _] -> not String.contains?(prefix, [":", "&", "%", "\\"])
    end
  end
end
