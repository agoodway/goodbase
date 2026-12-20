defmodule GoodBaseWeb.Components.TemplatesTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  import GoodBaseWeb.Components.Templates

  alias GoodBase.Templates.{Part, Template}

  defmodule UnsafeCustomKind do
    use GoodBase.Templates.Kind

    @impl true
    def key, do: "custom_raw"

    @impl true
    def label, do: "Custom raw"

    @impl true
    def plural_label, do: "Custom raw"

    @impl true
    def parts(_template), do: [%Part{name: :body, label: "Body", input: :textarea}]

    @impl true
    def post_render(_template, parts, _opts) do
      {Map.merge(parts, %{format: :html, html: parts.body}), []}
    end
  end

  defmodule TestComponentSource do
    @behaviour GoodBase.Templates.Source

    @impl true
    def key, do: "ui"

    @impl true
    def name, do: "UI"

    @impl true
    def templates do
      [
        %Template{
          key: "ui:text_notice",
          kind: "component",
          label: "Text notice",
          description: "Plain text notice.",
          defaults: %{body: "Hello {{ name }}"},
          sample: %{"name" => "Ada"},
          meta: %{format: :text}
        },
        %Template{
          key: "ui:markdown_banner",
          kind: "component",
          label: "Markdown banner",
          description: "Markdown banner.",
          defaults: %{body: "**Welcome**, {{ name }}!\n\n<script>alert(1)</script>"},
          sample: %{"name" => "Ada"},
          meta: %{format: :markdown}
        },
        %Template{
          key: "ui:html_card",
          kind: "component",
          label: "HTML card",
          description: "Sanitized HTML card with slot.",
          defaults: %{
            body:
              ~S[<section class="card" onclick="evil()"><h2>{{ title }}</h2>{{ content }}<script>alert(2)</script></section>]
          },
          sample: %{"title" => "Upgrade", "content" => "<p>Slot preview</p>"},
          meta: %{format: :html, supports_slot: true}
        },
        %Template{
          key: "ui:double_slot",
          kind: "component",
          label: "Double slot",
          description: "HTML card repeating {{ content }} twice.",
          defaults: %{
            body: "<div class=\"a\">{{ content }}</div><div class=\"b\">{{ content }}</div>"
          },
          sample: %{"content" => "<p>Slot</p>"},
          meta: %{format: :html, supports_slot: true}
        },
        %Template{
          key: "ui:optional_banner",
          kind: "component",
          label: "Optional banner",
          description: "Blank when message is empty.",
          defaults: %{body: "{% if message != blank %}{{ message }}{% endif %}"},
          sample: %{"message" => "Scheduled maintenance"},
          meta: %{format: :text}
        },
        %Template{
          key: "ui:custom_raw_payload",
          kind: "custom_raw",
          label: "Custom raw payload",
          description: "Non-component kind returning format: :html.",
          defaults: %{body: "<script>alert(1)</script>"},
          sample: %{}
        }
      ]
    end
  end

  setup do
    original = Application.get_env(:goodbase, GoodBase.Templates)

    Application.put_env(:goodbase, GoodBase.Templates,
      kinds: [UnsafeCustomKind],
      sources: [TestComponentSource]
    )

    on_exit(fn ->
      if original,
        do: Application.put_env(:goodbase, GoodBase.Templates, original),
        else: Application.delete_env(:goodbase, GoodBase.Templates)
    end)

    :ok
  end

  test "renders :text format escaped by HEEx" do
    assigns = %{name: "<b>Ada</b>"}

    html =
      rendered_to_string(~H"""
      <.template_block key="ui:text_notice" variables={%{"name" => @name}} id="notice" />
      """)

    assert html =~ ~s(id="notice")
    assert html =~ "Hello &lt;b&gt;Ada&lt;/b&gt;"
    refute html =~ "<b>Ada</b>"
  end

  test "renders :markdown format inside .template-prose and strips raw script tags" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.template_block key="ui:markdown_banner" variables={%{"name" => "Grace"}} class="extra" />
      """)

    assert html =~ "template-prose"
    assert html =~ "extra"
    assert html =~ "<strong>Welcome</strong>, Grace!"
    refute html =~ "<script>"
    refute html =~ "alert(1)"
  end

  test "renders :html format with slot while sanitizing template HTML and preserving slot phx-click" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.template_block key="ui:html_card" variables={%{"title" => "Pro <em>Plan</em>"}}>
        <button type="button" phx-click="upgrade">Go Pro</button>
      </.template_block>
      """)

    assert html =~ ~s(<section class="card">)
    assert html =~ "<h2>Pro &lt;em&gt;Plan&lt;/em&gt;</h2>"
    assert html =~ ~s(type="button")
    assert html =~ ~s(phx-click="upgrade")
    assert html =~ ">Go Pro</button>"
    refute html =~ "onclick"
    refute html =~ "<script>"
    refute html =~ "alert(2)"
  end

  test "replaces every {{ content }} occurrence in slotted HTML without leaking markers" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.template_block key="ui:double_slot"><span>CTA</span></.template_block>
      """)

    assert html =~
             ~r{<div class="a"><span[^>]*>CTA</span></div><div class="b"><span[^>]*>CTA</span></div>}

    refute html =~ "__GB_SLOT_"
  end

  test "escapes non-component kinds even when post_render returns format: :html" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.template_block key="ui:custom_raw_payload" />
      """)

    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute html =~ "<script>"
  end

  test "hides blank templates by default and renders wrapper when hide_when_blank is false" do
    assigns = %{}

    hidden =
      rendered_to_string(~H"""
      <.template_block key="ui:optional_banner" variables={%{"message" => ""}} id="opt" />
      """)

    assert String.trim(hidden) == ""

    shown =
      rendered_to_string(~H"""
      <.template_block
        key="ui:optional_banner"
        variables={%{"message" => ""}}
        hide_when_blank={false}
        id="opt"
      />
      """)

    assert shown =~ ~s(id="opt")
  end
end
