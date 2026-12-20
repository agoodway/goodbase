defmodule GoodBaseWeb.Components.ConversationTest do
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import GoodBaseWeb.Components.Conversation

  test "composer disables Send when empty and enables it with text or attachments" do
    assigns = %{}

    empty_html =
      rendered_to_string(~H"""
      <.composer id="test-composer" name="message[body]" value="" />
      """)

    assert empty_html =~ ~s(id="test-composer")
    assert empty_html =~ ~s(data-has-attachments="false")
    assert empty_html =~ ~s(aria-label="Send message")
    assert empty_html =~ "Enter to send"
    assert disabled_send?(empty_html)

    filled_html =
      rendered_to_string(~H"""
      <.composer id="test-composer" name="message[body]" value="Need help with billing" />
      """)

    refute disabled_send?(filled_html)

    attached_html =
      rendered_to_string(~H"""
      <.composer id="test-composer" name="message[body]" value="">
        <:attachments>
          <div class="ui-composer-attachment">
            <span class="ui-composer-thumb">preview</span>
          </div>
        </:attachments>
      </.composer>
      """)

    assert attached_html =~ ~s(data-has-attachments="true")
    refute disabled_send?(attached_html)
  end

  test "composer renders file chips for non-image upload entries, custom attach icon, and paste support" do
    upload = %Phoenix.LiveView.UploadConfig{
      name: :chat_attachments,
      ref: "phx-test-upload",
      accept: ".png,.pdf,.txt",
      max_entries: 3,
      max_file_size: 10_000_000,
      entries: [
        %Phoenix.LiveView.UploadEntry{
          ref: "entry-img",
          upload_ref: "phx-test-upload",
          upload_config: :chat_attachments,
          client_name: "shot.png",
          client_type: "image/png",
          client_size: 1200,
          valid?: true
        },
        %Phoenix.LiveView.UploadEntry{
          ref: "entry-pdf",
          upload_ref: "phx-test-upload",
          upload_config: :chat_attachments,
          client_name: "invoice.pdf",
          client_type: "application/pdf",
          client_size: 4096,
          valid?: true
        },
        %Phoenix.LiveView.UploadEntry{
          ref: "entry-svg",
          upload_ref: "phx-test-upload",
          upload_config: :chat_attachments,
          client_name: "vector.svg",
          client_type: "image/svg+xml",
          client_size: 512,
          valid?: true
        }
      ],
      errors: []
    }

    assigns = %{upload: upload}

    html =
      rendered_to_string(~H"""
      <.composer
        id="files-composer"
        name="message[body]"
        value=""
        upload={@upload}
        attach_id="files-attach"
        attach_icon="hero-paper-clip-mini"
        attach_label="Attach a file"
        on_cancel_upload="cancel"
      />
      """)

    doc = LazyHTML.from_fragment(html)
    assert html =~ ~s(data-has-attachments="true")
    assert html =~ "hero-paper-clip-mini"
    assert html =~ "invoice.pdf"
    assert html =~ "vector.svg"
    assert Enum.count(LazyHTML.query(doc, ".ui-composer-thumb")) == 1
    assert Enum.count(LazyHTML.query(doc, ".ui-composer-file")) == 2
    refute disabled_send?(html)
  end

  test "composer swaps Send for Stop while streaming and honors explicit send_disabled" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.composer
        id="stream-composer"
        name="message[body]"
        value="Follow-up draft"
        streaming
        on_stop="stop_run"
      />
      """)

    doc = LazyHTML.from_fragment(html)
    assert html =~ ~s(data-streaming="true")
    assert Enum.empty?(LazyHTML.query(doc, "button[data-composer-send]"))
    stop = LazyHTML.query(doc, "button[data-composer-stop]")
    assert Enum.count(stop) == 1
    assert LazyHTML.attribute(stop, "phx-click") == ["stop_run"]
    assert LazyHTML.attribute(stop, "aria-label") == ["Stop generating"]
    assert LazyHTML.attribute(stop, "disabled") == []

    stop_disabled =
      rendered_to_string(~H"""
      <.composer id="no-stop" name="message[body]" value="Draft" streaming />
      """)
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(stop_disabled, "button[data-composer-stop][disabled]") |> Enum.count() ==
             1

    explicit_disabled =
      rendered_to_string(~H"""
      <.composer id="disabled-send" name="message[body]" value="Ready" send_disabled={true} />
      """)
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(explicit_disabled, "#disabled-send")
           |> LazyHTML.attribute("data-send-disabled") == ["true"]

    assert LazyHTML.query(explicit_disabled, "button[data-composer-send][disabled]")
           |> Enum.count() == 1
  end

  test "bubble supports streaming and prose attributes" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.bubble variant="ghost" prose streaming>
        <p>Token chunk</p>
      </.bubble>
      """)

    doc = LazyHTML.from_fragment(html)
    assert LazyHTML.query(doc, ".ui-bubble[aria-busy=true]") |> Enum.count() == 1

    assert LazyHTML.query(doc, ".ui-bubble-content.ui-prose.ui-bubble-streaming") |> Enum.count() ==
             1
  end

  test "reasoning_block renders inline thinking state, active details, and collapsible done details" do
    assigns = %{}

    inline =
      ~H"""
      <.reasoning_block id="r-inline" state="thinking" />
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(inline, "#r-inline.ui-reasoning-inline[role=status]") |> Enum.count() ==
             1

    assert LazyHTML.query(inline, "#r-inline .ui-spinner") |> Enum.count() == 1
    assert LazyHTML.text(inline) =~ "Thinking…"

    thinking_details =
      ~H"""
      <.reasoning_block id="r-active" state="thinking" open>
        Inspecting middleware.
      </.reasoning_block>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(thinking_details, "details#r-active.ui-reasoning[open]")
           |> Enum.count() == 1

    assert LazyHTML.query(thinking_details, "summary .ui-spinner") |> Enum.count() == 1
    assert LazyHTML.query(thinking_details, ".ui-reasoning-chevron") |> Enum.count() == 0
    assert LazyHTML.query(thinking_details, "summary") |> LazyHTML.text() =~ "Thinking…"

    details =
      ~H"""
      <.reasoning_block id="r-done" duration="5s">
        Checking auth middleware.
      </.reasoning_block>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    details_el = LazyHTML.query(details, "details#r-done.ui-reasoning")
    assert Enum.count(details_el) == 1
    [mounted] = LazyHTML.attribute(details_el, "phx-mounted")
    assert mounted =~ "ignore_attrs"
    assert mounted =~ "open"
    assert LazyHTML.query(details, "summary") |> LazyHTML.text() =~ "Thought for 5s"

    body = LazyHTML.query(details, ".ui-reasoning-body")
    assert LazyHTML.text(body) =~ "Checking auth middleware."
    assert LazyHTML.attribute(body, "tabindex") == ["0"]
    assert LazyHTML.attribute(body, "role") == ["region"]
    assert LazyHTML.attribute(body, "aria-label") == ["Thought for 5s"]

    custom =
      ~H"""
      <.reasoning_block id="r-custom" label="Custom summary">Notes</.reasoning_block>
      <.reasoning_block id="r-plain">Notes</.reasoning_block>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(custom, "#r-custom summary") |> LazyHTML.text() =~ "Custom summary"
    assert LazyHTML.query(custom, "#r-plain summary") |> LazyHTML.text() =~ "Thought"
  end

  test "message_actions renders copy button, pressed toggles, normalized values, and overflow slot" do
    assigns = %{}

    html =
      ~H"""
      <.message_actions id="acts" copy_value="Hello">
        <:action
          id="up"
          icon="hero-hand-thumb-up-mini"
          label="Helpful"
          pressed={true}
          phx-click="rate"
          values={%{"phx-value-extra" => "1", rating: "up"}}
        />
        <:action
          id="down"
          icon="hero-hand-thumb-down-mini"
          label="Not helpful"
          pressed={false}
          on_click="rate"
          values={%{rating: "down"}}
        />
        <:action id="retry" icon="hero-arrow-path-mini" label="Retry" on_click="retry" />
        <:more><span id="overflow-slot">More</span></:more>
      </.message_actions>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(html, "#acts[role=toolbar]") |> Enum.count() == 1

    assert LazyHTML.query(html, "#acts-copy") |> LazyHTML.attribute("data-copy-value") == [
             "Hello"
           ]

    up = LazyHTML.query(html, "#up")
    assert LazyHTML.attribute(up, "aria-pressed") == ["true"]
    assert LazyHTML.attribute(up, "phx-click") == ["rate"]
    assert LazyHTML.attribute(up, "phx-value-rating") == ["up"]
    assert LazyHTML.attribute(up, "phx-value-extra") == ["1"]

    down = LazyHTML.query(html, "#down")
    assert LazyHTML.attribute(down, "aria-pressed") == ["false"]
    assert LazyHTML.attribute(down, "phx-click") == ["rate"]
    assert LazyHTML.attribute(down, "phx-value-rating") == ["down"]

    retry = LazyHTML.query(html, "#retry")
    assert LazyHTML.attribute(retry, "aria-pressed") == []
    assert LazyHTML.attribute(retry, "phx-click") == ["retry"]

    assert LazyHTML.query(html, "#overflow-slot") |> Enum.count() == 1
  end

  test "citation supports static, link, and inline popover preview modes inside paragraphs" do
    assigns = %{}

    html =
      ~H"""
      <.citation index={1} label="Source 1" />
      <.citation index={2} label="Source 2" href="https://example.com" target="_blank" />
      <p id="prose-p">
        Before
        <.citation id="c-3" index={3} label="Source 3" href="https://example.com/rfc" target="_blank">
          <:preview title="RFC 8725">Pin algorithms.</:preview>
        </.citation>
        and
        <.citation id="c-4" index={4} label="Source 4">
          <:preview>Untitled preview without link.</:preview>
        </.citation>
        after.
      </p>
      """
      |> rendered_to_string()
      |> LazyHTML.from_document()

    static = LazyHTML.query(html, "span.ui-citation")
    assert LazyHTML.attribute(static, "aria-label") == []
    assert LazyHTML.query(static, "[aria-hidden=true]") |> LazyHTML.text() == "1"
    assert LazyHTML.query(static, ".sr-only") |> LazyHTML.text() == "Source 1"

    direct_link = LazyHTML.query(html, "a.ui-citation")
    assert LazyHTML.attribute(direct_link, "href") == ["https://example.com"]
    assert LazyHTML.attribute(direct_link, "target") == ["_blank"]
    assert LazyHTML.attribute(direct_link, "rel") == ["noopener noreferrer"]

    # Inline popover stays phrasing-only so HTML5 parsing keeps the paragraph intact.
    assert LazyHTML.query(html, "p#prose-p") |> Enum.count() == 1
    assert LazyHTML.query(html, "p#prose-p div") |> Enum.count() == 0

    assert LazyHTML.query(html, "p#prose-p button#c-3-trigger[popovertarget=c-3]") |> Enum.count() ==
             1

    assert LazyHTML.query(html, "p#prose-p span#c-3[popover=auto][role=dialog]") |> Enum.count() ==
             1

    assert LazyHTML.query(html, "#c-3 .popover-title") |> LazyHTML.text() |> String.trim() ==
             "RFC 8725"

    assert LazyHTML.query(html, "#c-3") |> LazyHTML.text() =~ "Pin algorithms."

    preview_link = LazyHTML.query(html, "#c-3 a")
    assert LazyHTML.attribute(preview_link, "href") == ["https://example.com/rfc"]
    assert LazyHTML.attribute(preview_link, "target") == ["_blank"]
    assert LazyHTML.attribute(preview_link, "rel") == ["noopener noreferrer"]

    untitled = LazyHTML.query(html, "span#c-4[popover=auto][role=dialog]")
    assert LazyHTML.attribute(untitled, "aria-label") == ["Source 4"]
    assert LazyHTML.query(untitled, "a") |> Enum.count() == 0

    assert_raise ArgumentError, ~r/requires an :id when :preview is set/, fn ->
      rendered_to_string(~H"""
      <.citation index={1} label="Missing id">
        <:preview>Oops</:preview>
      </.citation>
      """)
    end
  end

  test "citation and citation_list reject unsafe URL schemes and normalize allowed URLs" do
    assigns = %{}

    unsafe_urls = [
      "javascript:alert(1)",
      "JAVASCRIPT:alert(1)",
      "java\tscript:alert(1)",
      "data:text/html,<script>alert(1)</script>",
      "//evil.example/path",
      "file:///etc/passwd",
      "",
      "   "
    ]

    for {url, idx} <- Enum.with_index(unsafe_urls, 1) do
      assigns = %{url: url, idx: idx}

      rendered =
        ~H"""
        <.citation index={@idx} label="Untrusted" href={@url} />
        <.citation id={"p-#{@idx}"} index={@idx} label="Untrusted preview" href={@url}>
          <:preview>Snippet</:preview>
        </.citation>
        <.citation_list>
          <:source index={@idx} title="Untrusted source" href={@url} />
        </.citation_list>
        """
        |> rendered_to_string()
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(rendered, "a") |> Enum.count() == 0,
             "expected unsafe href #{inspect(url)} not to render an anchor"
    end

    safe =
      ~H"""
      <.citation index={1} label="Uppercase" href="  HTTPS://example.com/docs  " />
      <.citation index={2} label="Relative" href="/docs/auth" />
      <.citation index={3} label="Fragment" href="#sec-1" />
      <.citation index={4} label="Mail" href="MAILTO:ops@example.com" />
      <.citation_list>
        <:source index={1} title="auth.ex" meta="L42" href="#auth" />
        <:source index={2} title="RFC 8725" href="https://example.com" target="_blank" />
        <:source index={3} title="Local note" />
      </.citation_list>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(safe, "a.ui-citation") |> LazyHTML.attribute("href") == [
             "https://example.com/docs",
             "/docs/auth",
             "#sec-1",
             "mailto:ops@example.com"
           ]

    list_links = LazyHTML.query(safe, "nav.ui-citations a.ui-citations-link")
    assert LazyHTML.attribute(list_links, "href") == ["#auth", "https://example.com"]

    assert LazyHTML.query(safe, "nav.ui-citations a[target=_blank]") |> LazyHTML.attribute("rel") ==
             ["noopener noreferrer"]

    assert LazyHTML.query(safe, "nav.ui-citations .ui-citations-meta") |> LazyHTML.text() == "L42"
    assert LazyHTML.query(safe, "nav.ui-citations span.ui-citations-link") |> Enum.count() == 1
  end

  test "approval_card handles tool approval, custom actions, structured questions, and resolved states" do
    assigns = %{}

    tool =
      ~H"""
      <.approval_card
        id="ap-1"
        title="Run migration"
        approve_variant="danger"
        on_approve="approve"
        on_deny="deny"
      >
        <p>Applies pending migrations.</p>
      </.approval_card>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(tool, "#ap-1.ui-approval-card-pending.ui-approval-card-danger")
           |> Enum.count() == 1

    assert LazyHTML.query(tool, "#ap-1-approve") |> LazyHTML.attribute("phx-click") == ["approve"]
    assert LazyHTML.query(tool, "#ap-1-deny") |> LazyHTML.attribute("phx-click") == ["deny"]

    custom_actions =
      ~H"""
      <.approval_card id="ap-custom" title="Custom decision" on_approve="ignored">
        <:actions>
          <button id="ap-custom-btn" type="button">Escalate</button>
        </:actions>
      </.approval_card>
      <.approval_card id="ap-empty" title="Read-only pending">
        <p>Waiting on peer.</p>
      </.approval_card>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(custom_actions, "#ap-custom-btn") |> Enum.count() == 1
    assert LazyHTML.query(custom_actions, "#ap-custom-approve") |> Enum.count() == 0
    assert LazyHTML.query(custom_actions, "#ap-empty .ui-approval-footer") |> Enum.count() == 0

    questions =
      ~H"""
      <.approval_card
        id="ap-2"
        title="Pick target"
        on_submit="save_q"
        on_change="change_q"
        on_cancel="skip_q"
      >
        <:question
          legend="Target"
          name="target"
          type="radio"
          selected="staging"
          options={[%{id: "t-s", value: "staging", label: "Staging"}]}
        />
        <:question
          legend="Checks"
          name="checks[]"
          type="checkbox"
          selected={["lint"]}
          allow_empty
          errors={["Select at least one check"]}
          options={[
            %{id: "c-l", value: "lint", label: "Lint"},
            %{id: "c-t", value: "test", label: "Test"}
          ]}
        />
      </.approval_card>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(
             questions,
             "form#ap-2-form[method=post][phx-submit=save_q][phx-change=change_q]"
           )
           |> Enum.count() == 1

    assert LazyHTML.query(questions, "input[type=radio][name=target][value=staging][checked]")
           |> Enum.count() == 1

    assert LazyHTML.query(questions, "input[type=checkbox][name='checks[]'][value=lint][checked]")
           |> Enum.count() == 1

    assert LazyHTML.query(questions, "input[type=hidden][name='checks[]'][value='']")
           |> Enum.count() == 1

    assert LazyHTML.text(questions) =~ "Select at least one check"
    assert LazyHTML.query(questions, "#ap-2-cancel") |> Enum.count() == 1

    assert_raise ArgumentError, ~r/requires :on_submit when :question is set/, fn ->
      rendered_to_string(~H"""
      <.approval_card id="ap-missing" title="Missing submit">
        <:question
          legend="Target"
          name="target"
          options={[%{id: "m-1", value: "a", label: "A"}]}
        />
      </.approval_card>
      """)
    end

    resolved =
      ~H"""
      <.approval_card
        id="ap-3"
        title="Run migration"
        status="approved"
        approve_variant="danger"
        resolved_summary="Approved by Ada"
      />
      <.approval_card id="ap-4" title="Drop index" status="denied" resolved_summary="Denied" />
      <.approval_card id="ap-5" title="Timeout" status="expired" resolved_summary="Expired" />
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(resolved, ".ui-approval-body") |> Enum.count() == 0
    assert LazyHTML.query(resolved, ".ui-approval-card-danger") |> Enum.count() == 0

    assert LazyHTML.query(resolved, "#ap-3 .ui-approval-resolved") |> LazyHTML.text() =~
             "Approved by Ada"

    assert LazyHTML.query(resolved, "#ap-3 .status-badge-primary") |> LazyHTML.text() =~
             "Approved"

    assert LazyHTML.query(resolved, "#ap-4 .status-badge-error") |> LazyHTML.text() =~ "Denied"
    assert LazyHTML.query(resolved, "#ap-5 .status-badge-error") |> LazyHTML.text() =~ "Expired"
  end

  test "secret_card renders masked POST form without echoing values and unmounts on resolution" do
    assigns = %{}

    pending =
      ~H"""
      <.secret_card
        id="sec-1"
        title="API token"
        on_submit="save_sec"
        on_cancel="cancel_sec"
        errors={["Token prefix is invalid"]}
      >
        Sent directly to the runner.
      </.secret_card>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(pending, "form#sec-1-form[method=post][phx-submit=save_sec]")
           |> Enum.count() == 1

    assert LazyHTML.query(pending, "#sec-1-cancel") |> LazyHTML.attribute("phx-click") == [
             "cancel_sec"
           ]

    input = LazyHTML.query(pending, "input#sec-1-input")
    assert LazyHTML.attribute(input, "type") == ["password"]
    assert LazyHTML.attribute(input, "autocomplete") == ["new-password"]
    assert LazyHTML.attribute(input, "data-1p-ignore") == ["true"]
    assert LazyHTML.attribute(input, "data-lpignore") == ["true"]
    assert LazyHTML.attribute(input, "data-bwignore") == ["true"]
    assert [hook] = LazyHTML.attribute(input, "phx-hook")
    assert hook =~ "SecretInput"
    assert LazyHTML.attribute(input, "value") == [""]
    assert LazyHTML.text(pending) =~ "Token prefix is invalid"

    resolved =
      ~H"""
      <.secret_card
        id="sec-2"
        title="API token"
        status="provided"
        on_submit="save_sec"
        resolved_summary="Stored"
      />
      <.secret_card
        id="sec-3"
        title="API token"
        status="cancelled"
        on_submit="save_sec"
        resolved_summary="Cancelled by user"
      />
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(resolved, "input") |> Enum.count() == 0

    assert LazyHTML.query(resolved, "#sec-2 .status-badge-primary") |> LazyHTML.text() =~
             "Provided"

    assert LazyHTML.query(resolved, "#sec-2 .ui-approval-resolved") |> LazyHTML.text() =~ "Stored"

    assert LazyHTML.query(resolved, "#sec-3 .status-badge-error") |> LazyHTML.text() =~
             "Cancelled"

    assert LazyHTML.query(resolved, "#sec-3 .ui-approval-resolved") |> LazyHTML.text() =~
             "Cancelled by user"
  end

  defp disabled_send?(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("button[data-composer-send][disabled]")
    |> Enum.any?()
  end
end
