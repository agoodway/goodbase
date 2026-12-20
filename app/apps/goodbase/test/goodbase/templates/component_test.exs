defmodule GoodBase.Templates.ComponentTest do
  use ExUnit.Case, async: true

  alias GoodBase.Templates.{HTMLSanitizer, Template}
  alias GoodBase.Templates.Kinds.Component

  defmodule MinimalScrubber do
    use HtmlSanitizeEx
    allow_tag_with_these_attributes("strong", [])
  end

  defp component_template(meta, sample \\ %{}) do
    %Template{
      key: "test:block",
      kind: "component",
      label: "Test block",
      description: "Test component template",
      defaults: %{body: "Hello"},
      sample: sample,
      meta: meta
    }
  end

  describe "HTMLSanitizer" do
    test "keeps semantic HTML, safe attributes, and safe URIs" do
      html =
        ~s(<section class="banner" aria-label="Promo"><h2>Hello</h2><p>Visit <a href="https://example.com" rel="noopener">site</a> or <a href="/pricing">pricing</a></p><img src="https://example.com/logo.png" alt="Logo" width="32"></section>)

      sanitized = HTMLSanitizer.sanitize(html)
      assert sanitized =~ ~s(<section class="banner" aria-label="Promo">)
      assert sanitized =~ "<h2>Hello</h2>"
      assert sanitized =~ ~s(<a href="https://example.com" rel="noopener">site</a>)
      assert sanitized =~ ~s(<a href="/pricing">pricing</a>)
      assert sanitized =~ ~s(<img src="https://example.com/logo.png" alt="Logo" width="32")
    end

    test "drops script, style, iframe, object, embed, and noscript subtrees completely" do
      html =
        ~S[<p>Safe</p><script>alert("xss")</script><style>body{display:none}</style><iframe src="https://evil.test">frame</iframe><object data="x">obj</object><embed src="x"><noscript>no</noscript>]

      sanitized = HTMLSanitizer.sanitize(html)
      assert sanitized == "<p>Safe</p>"
      refute sanitized =~ "alert"
      refute sanitized =~ "display:none"
      refute sanitized =~ "evil.test"
    end

    test "strips event handlers, phx-* bindings, inline styles, and unsafe URI schemes" do
      html =
        ~S[<div onclick="alert(1)" phx-click="delete" style="color:red"><a href="javascript:alert(1)">Click</a><img src="data:image/svg+xml,<svg/>" onerror="alert(2)"></div>]

      sanitized = HTMLSanitizer.sanitize(html)
      refute sanitized =~ "onclick"
      refute sanitized =~ "phx-click"
      refute sanitized =~ "style="
      refute sanitized =~ "javascript:"
      refute sanitized =~ "data:"
      refute sanitized =~ "onerror"
      assert sanitized =~ "<a>Click</a>"
    end

    test "blocks newline-split, entity-encoded, mixed-case, and protocol-relative URIs" do
      payloads = [
        ~s[<a href="javascript\n:\nmailto:alert(1)">a</a>],
        ~s[<a href="javascript\n:\nhttp://%0aalert(1)">b</a>],
        ~s[<a href="javascript&#x0a;:&#x0a;mailto:alert(1)">c</a>],
        ~s[<a href="JaVaScRiPt:alert(1)">d</a>],
        ~s[<a href="//evil.test/x">e</a>],
        ~s[<a href="\\\\evil.test/x">f</a>],
        ~s[<img src="mailto:x@y.test" alt="m">],
        ~s[<img src="javascript\n:alert(1)" alt="j">]
      ]

      for payload <- payloads do
        sanitized = HTMLSanitizer.sanitize(payload)

        refute sanitized =~ "href=",
               "expected href stripped for #{inspect(payload)}: #{sanitized}"

        refute sanitized =~ "src=", "expected src stripped for #{inspect(payload)}: #{sanitized}"
      end

      safe =
        ~s(<a href="mailto:support@example.com">mail</a><a href="tel:+15551234567">call</a><a href="/pricing?plan=pro">pricing</a><a href="#top">top</a>)

      sanitized = HTMLSanitizer.sanitize(safe)
      assert sanitized =~ ~s(href="mailto:support@example.com")
      assert sanitized =~ ~s(href="tel:+15551234567")
      assert sanitized =~ ~s(href="/pricing?plan=pro")
      assert sanitized =~ ~s(href="#top")
    end
  end

  describe "Component.post_render/3" do
    test "renders :markdown via MDEx with GFM extensions and strips raw HTML" do
      template = component_template(%{format: :markdown})

      markdown = """
      # Welcome

      **Bold** and ~~strike~~ with [a link](https://example.com).

      | Col | Val |
      | --- | --- |
      | A   | 1   |

      <script>alert('xss')</script>
      """

      {rendered, []} = Component.post_render(template, %{body: markdown}, [])

      assert rendered.format == :markdown
      assert rendered.html =~ "<h1>Welcome</h1>"
      assert rendered.html =~ "<strong>Bold</strong>"
      assert rendered.html =~ "<del>strike</del>"
      assert rendered.html =~ ~s(<a href="https://example.com">a link</a>)
      assert rendered.html =~ "<table>"
      refute rendered.html =~ "<script>"
      refute rendered.html =~ "alert"
    end

    test "sanitizes :html output and respects per-template custom scrubber" do
      template = component_template(%{format: :html, scrubber: MinimalScrubber})
      {rendered, []} = Component.post_render(template, %{body: "<p><strong>Hi</strong></p>"}, [])

      assert rendered.format == :html
      assert rendered.html == "<strong>Hi</strong>"
    end

    test "passes :text through unmodified with :text format" do
      template = component_template(%{format: :text})
      {rendered, []} = Component.post_render(template, %{body: "<b>Not HTML</b>"}, [])

      assert rendered.format == :text
      assert rendered.body == "<b>Not HTML</b>"
      refute Map.has_key?(rendered, :html)
    end
  end

  describe "Component.validate_template/1" do
    test "accepts valid :html, :markdown, :text, and slotted :html templates" do
      assert :ok = Component.validate_template(component_template(%{format: :text}))
      assert :ok = Component.validate_template(component_template(%{format: :markdown}))
      assert :ok = Component.validate_template(component_template(%{format: :html}))

      assert :ok =
               Component.validate_template(
                 component_template(%{format: :html, supports_slot: true}, %{"content" => "Slot"})
               )
    end

    test "rejects missing/invalid format, invalid slot config, and invalid scrubber" do
      assert {:error, msg} = Component.validate_template(component_template(%{}))
      assert msg =~ "meta.format"

      assert {:error, msg} =
               Component.validate_template(
                 component_template(%{format: :markdown, supports_slot: true}, %{
                   "content" => "x"
                 })
               )

      assert msg =~ "only supported for :html"

      assert {:error, msg} =
               Component.validate_template(
                 component_template(%{format: :html, supports_slot: true}, %{})
               )

      assert msg =~ ~s("content")

      assert {:error, msg} =
               Component.validate_template(
                 component_template(%{format: :html, scrubber: NonExistentScrubber})
               )

      assert msg =~ "scrubber"
    end
  end
end
