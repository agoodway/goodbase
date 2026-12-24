defmodule GoodBase.TemplatesTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.{Cache, EmailTemplates, Templates}
  alias GoodBase.Templates.{Catalog, Override, Part, Template}

  defmodule PushKind do
    use GoodBase.Templates.Kind

    @impl true
    def key, do: "push"

    @impl true
    def label, do: "Push"

    @impl true
    def plural_label, do: "Push notifications"

    @impl true
    def parts(_template) do
      [
        %Part{name: :title, label: "Title", input: :text, required: true, max_length: 120},
        %Part{name: :body, label: "Body", input: :textarea, rows: 4, required: true}
      ]
    end
  end

  defmodule BehaviourOnlyKind do
    @behaviour GoodBase.Templates.Kind

    @impl true
    def key, do: "webhook"

    @impl true
    def label, do: "Webhook"

    @impl true
    def plural_label, do: "Webhooks"

    @impl true
    def parts(_template) do
      [%Part{name: :body, label: "Payload", input: :textarea, rows: 4, required: true}]
    end
  end

  defmodule MultiKindSource do
    @behaviour GoodBase.Templates.Source

    @impl true
    def key, do: "product"

    @impl true
    def name, do: "Product"

    @impl true
    def templates do
      [
        %Template{
          key: "product:verify_code",
          kind: "sms",
          label: "Verification code",
          description: "Sent when a user verifies their phone number.",
          defaults: %{body: "Your code is {{ code }}."},
          sample: %{"code" => "482910"}
        },
        %Template{
          key: "product:static_banner",
          kind: "component",
          label: "Static banner",
          description: "A Markdown banner with no declared variables.",
          defaults: %{body: "## Maintenance\n\nAll systems **operational**."},
          meta: %{format: :markdown}
        },
        %Template{
          key: "product:promo_html",
          kind: "component",
          label: "Promo HTML",
          description: "An HTML block with a slot.",
          defaults: %{
            body: "<section class=\"promo\"><h2>{{ headline }}</h2>{{ content }}</section>"
          },
          sample: %{"headline" => "Spring sale", "content" => "<p>Slot body</p>"},
          meta: %{format: :html, supports_slot: true}
        },
        %Template{
          key: "product:alert_push",
          kind: "push",
          label: "Alert push",
          description: "Custom kind push notification.",
          defaults: %{title: "Alert: {{ title }}", body: "{{ detail }}"},
          sample: %{"title" => "Deploy", "detail" => "Build #42 finished"}
        }
      ]
    end
  end

  defmodule LegacyEmailSource do
    @behaviour GoodBase.EmailTemplates.Source

    @impl true
    def key, do: "legacy"

    @impl true
    def name, do: "Legacy"

    @impl true
    def templates do
      [
        %GoodBase.EmailTemplates.Template{
          key: "legacy:hello",
          label: "Legacy hello",
          description: "Defined using GoodBase.EmailTemplates.Source.",
          defaults: %{subject: "Hi {{ name }}", text_body: "Hello {{ name }}"},
          sample: %{"name" => "Ada"}
        }
      ]
    end
  end

  defmodule BadSource do
    @behaviour GoodBase.Templates.Source

    @impl true
    def key, do: "broken"

    @impl true
    def name, do: "Broken"

    @impl true
    def templates do
      [
        %Template{
          key: "broken:missing_var",
          kind: "sms",
          label: "Broken SMS",
          description: "References an undeclared variable.",
          defaults: %{body: "Hi {{ unknown_var }}"},
          sample: %{}
        }
      ]
    end
  end

  def send_test_sms(template, rendered, user) do
    send(self(), {:sms_test_sent, template.key, rendered.body, user.email})
    {:ok, "Test SMS queued for #{user.email}."}
  end

  defp count_repo_queries(fun) do
    caller = self()
    counter = :counters.new(1, [])
    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler_id,
        [:goodbase, :repo, :query],
        fn _event, _measurements, _metadata, {pid, cnt} ->
          if self() == pid, do: :counters.add(cnt, 1, 1)
        end,
        {caller, counter}
      )

    try do
      result = fun.()
      {result, :counters.get(counter, 1)}
    after
      :telemetry.detach(handler_id)
    end
  end

  setup do
    orig_templates = Application.get_env(:goodbase, GoodBase.Templates)
    orig_sms = Application.get_env(:goodbase, GoodBase.Templates.Kinds.SMS)
    orig_email = Application.get_env(:goodbase, GoodBase.EmailTemplates)

    Application.put_env(:goodbase, GoodBase.Templates,
      kinds: [PushKind],
      sources: [MultiKindSource]
    )

    on_exit(fn ->
      restore_env(:goodbase, GoodBase.Templates, orig_templates)
      restore_env(:goodbase, GoodBase.Templates.Kinds.SMS, orig_sms)
      restore_env(:goodbase, GoodBase.EmailTemplates, orig_email)
    end)

    %{user: superadmin_fixture()}
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  describe "Catalog" do
    test "includes built-in kinds, custom kinds, and validates all templates" do
      kind_keys = Enum.map(Catalog.kinds(), & &1.key())
      assert kind_keys == ["email", "sms", "component", "push"]
      assert :ok = Catalog.validate!()
    end

    test "accepts a @behaviour-only custom kind that omits optional description/0 and icon/0" do
      Application.put_env(:goodbase, GoodBase.Templates,
        kinds: [PushKind, BehaviourOnlyKind],
        sources: [MultiKindSource]
      )

      assert "webhook" in Enum.map(Catalog.kinds(), & &1.key())
      assert :ok = Catalog.validate!()
    end

    test "adapts legacy GoodBase.EmailTemplates.Source entries automatically" do
      Application.put_env(:goodbase, GoodBase.EmailTemplates, sources: [LegacyEmailSource])

      assert {:ok, %Template{key: "legacy:hello", kind: "email"}} = Catalog.fetch("legacy:hello")
      assert :ok = Catalog.validate!()
    end

    test "raises on boot validation when a default references an undeclared variable" do
      Application.put_env(:goodbase, GoodBase.Templates, sources: [BadSource])

      assert_raise ArgumentError, ~r/unknown_var/, fn ->
        Catalog.validate!()
      end
    end
  end

  describe "multi-kind rendering and overrides" do
    test "renders SMS defaults, overrides, and rejects blank SMS", %{user: user} do
      assert Templates.render_part("product:verify_code", :body, %{"code" => "123456"}) ==
               "Your code is 123456."

      assert {:error, cs} =
               Templates.save(
                 "product:verify_code",
                 %{"body" => "{% if false %}x{% endif %}"},
                 user
               )

      assert %{body: ["renders blank"]} = errors_on(cs)

      {:ok, %Override{parts: %{"body" => "Code: {{ code }}"}}} =
        Templates.save("product:verify_code", %{"body" => "Code: {{ code }}"}, user)

      assert Templates.render_part("product:verify_code", :body, %{"code" => "999"}) ==
               "Code: 999"
    end

    test "renders static markdown component with default empty sample %{}", %{user: user} do
      rendered = Templates.render("product:static_banner")
      assert rendered.format == :markdown
      assert rendered.html =~ "<h2>Maintenance</h2>"
      assert rendered.html =~ "<strong>operational</strong>"

      assert {:error, cs} =
               Templates.save("product:static_banner", %{"body" => "Hi {{ who }}"}, user)

      assert [msg] = errors_on(cs).body
      assert msg =~ "who"

      {:ok, _} = Templates.save("product:static_banner", %{"body" => "### Updated"}, user)
      assert Templates.render("product:static_banner").html =~ "<h3>Updated</h3>"
    end

    test "renders HTML component with escaped variables, sanitization, and slot marker" do
      rendered =
        Templates.render(
          "product:promo_html",
          %{"headline" => "<script>alert(1)</script>Sale"},
          slot_marker: "__SLOT_HERE__"
        )

      assert rendered.format == :html
      assert rendered.html =~ "&lt;script&gt;alert(1)&lt;/script&gt;Sale"
      assert rendered.html =~ "__SLOT_HERE__"
      refute rendered.html =~ "<script>"
    end

    test "renders custom user-registered kind and supports overrides", %{user: user} do
      assert %{title: "Alert: Outage", body: "DB slow"} =
               Templates.render("product:alert_push", %{
                 "title" => "Outage",
                 "detail" => "DB slow"
               })

      {:ok, _} = Templates.save("product:alert_push", %{"title" => "[URGENT] {{ title }}"}, user)

      assert %{title: "[URGENT] Outage", body: "DB slow"} =
               Templates.render("product:alert_push", %{
                 "title" => "Outage",
                 "detail" => "DB slow"
               })
    end

    test "partial updates preserve omitted overrides, explicit nil clears a part, and non-binary values error",
         %{user: user} do
      {:ok, override} =
        Templates.save(
          "product:alert_push",
          %{"title" => "Custom {{ title }}", "body" => "Custom {{ detail }}"},
          user
        )

      {:ok, updated} =
        Templates.save("product:alert_push", %{"title" => "Updated {{ title }}"}, user)

      assert updated.parts == %{
               "title" => "Updated {{ title }}",
               "body" => "Custom {{ detail }}"
             }

      {:ok, cleared_title} =
        Templates.save("product:alert_push", %{"title" => nil}, user)

      assert cleared_title.parts == %{"body" => "Custom {{ detail }}"}

      {:ok, template, _} = Templates.get("product:alert_push")
      invalid = Templates.change(template, override, %{"title" => 123})
      refute invalid.valid?
      assert %{title: ["is invalid"]} = errors_on(invalid)
    end

    test "filters Templates.list/1 by kind, appends orphans only when unfiltered, and EmailTemplates.list/0 excludes non-email kinds" do
      Repo.insert!(%Override{key: "removed:sms", parts: %{"body" => "old"}})

      sms_keys = Templates.list(kind: "sms") |> Enum.map(& &1.template.key)
      assert sms_keys == ["product:verify_code"]

      all_rows = Templates.list()
      assert %{template: nil, override: %Override{key: "removed:sms"}} = List.last(all_rows)

      email_rows = EmailTemplates.list()
      email_kinds = for %{template: t} <- email_rows, t, do: t.kind
      assert Enum.uniq(email_kinds) == ["email"]
      assert %{template: nil, override: %Override{key: "removed:sms"}} = List.last(email_rows)
    end

    test "preview/4 does not crash when custom preview sample omits variables needed by a required default part" do
      {:ok, template, override} = Templates.get("notifications:immediate")
      changeset = Templates.change(template, override, %{})

      rendered = Templates.preview(template, changeset, %{})
      assert is_binary(rendered.subject) and rendered.subject != ""

      rendered_ctl =
        Templates.preview(template, changeset, %{
          "notification" => %{"title" => "bad\r\nheader"}
        })

      assert is_binary(rendered_ctl.subject) and rendered_ctl.subject != ""
    end

    test "runs configured SMS test_sender with custom preview sample", %{user: user} do
      Application.put_env(:goodbase, GoodBase.Templates.Kinds.SMS,
        test_sender: {__MODULE__, :send_test_sms}
      )

      {:ok, template, override} = Templates.get("product:verify_code")
      changeset = Templates.change(template, override, %{"body" => "OTP {{ code }}"})

      assert {:ok, msg} =
               Templates.send_test(template, changeset, user, %{"code" => "777888"})

      assert msg =~ user.email
      assert_received {:sms_test_sent, "product:verify_code", "OTP 777888", _email}
    end
  end

  describe "AST caching and fallback telemetry" do
    setup do
      cache = Module.concat(__MODULE__, :"Cache#{System.unique_integer([:positive])}")
      start_supervised!({Cache, name: cache, bypass_mode: false})
      %{cache: cache}
    end

    test "caches renders under Templates.cache_key?/1 keys and evicts on save and reset", %{
      cache: cache,
      user: user
    } do
      refute Templates.cache_key?({:feature_flag, :foo})

      Cache.with_dynamic_cache(cache, fn ->
        {first, first_queries} =
          count_repo_queries(fn ->
            Templates.render_part("product:verify_code", :body, %{"code" => "111"})
          end)

        assert first == "Your code is 111."
        assert first_queries == 1

        {second, second_queries} =
          count_repo_queries(fn ->
            Templates.render_part("product:verify_code", :body, %{"code" => "222"})
          end)

        assert second == "Your code is 222."
        assert second_queries == 0

        {:ok, stream} = Cache.stream(select: :key)
        keys = Enum.to_list(stream)
        assert keys != []
        assert Enum.all?(keys, &Templates.cache_key?/1)

        {:ok, _} = Templates.save("product:verify_code", %{"body" => "PIN {{ code }}"}, user)

        {after_save, after_save_queries} =
          count_repo_queries(fn ->
            Templates.render_part("product:verify_code", :body, %{"code" => "222"})
          end)

        assert after_save == "PIN 222"
        assert after_save_queries == 1

        {cached_override, cached_override_queries} =
          count_repo_queries(fn ->
            Templates.render_part("product:verify_code", :body, %{"code" => "444"})
          end)

        assert cached_override == "PIN 444"
        assert cached_override_queries == 0

        {:ok, stream} = Cache.stream(select: :key)
        assert Enum.all?(Enum.to_list(stream), &Templates.cache_key?/1)

        :ok = Templates.reset("product:verify_code")

        assert "Your code is 333." =
                 Templates.render_part("product:verify_code", :body, %{"code" => "333"})
      end)
    end

    test "respects legacy GoodBase.EmailTemplates cache_ttl_seconds config when setting is at default",
         %{cache: cache} do
      Application.put_env(:goodbase, GoodBase.EmailTemplates, cache_ttl_seconds: 0)

      Cache.with_dynamic_cache(cache, fn ->
        {_, q1} =
          count_repo_queries(fn ->
            Templates.render_part("product:verify_code", :body, %{"code" => "1"})
          end)

        {_, q2} =
          count_repo_queries(fn ->
            Templates.render_part("product:verify_code", :body, %{"code" => "2"})
          end)

        assert q1 == 1
        assert q2 == 1
      end)
    end

    test "emits [:goodbase, :templates, :render, :exception] on every fallback and throttles DB writes",
         %{cache: cache} do
      override =
        Repo.insert!(%Override{
          key: "product:verify_code",
          parts: %{"body" => "{{ code | base64_decode }}"}
        })

      ref = make_ref()
      pid = self()

      :telemetry.attach(
        "templates-fallback-#{inspect(ref)}",
        Templates.fallback_event(),
        fn _event, _measurements, meta, _ -> send(pid, {ref, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("templates-fallback-#{inspect(ref)}") end)

      Cache.with_dynamic_cache(cache, fn ->
        {first, first_queries} =
          count_repo_queries(fn ->
            Templates.render_part("product:verify_code", :body, %{"code" => "42"})
          end)

        assert first == "Your code is 42."
        assert first_queries == 2

        assert_received {^ref,
                         %{
                           key: "product:verify_code",
                           kind: "sms",
                           part: :body,
                           code: :render_error
                         }}

        {second, second_queries} =
          count_repo_queries(fn ->
            Templates.render_part("product:verify_code", :body, %{"code" => "99"})
          end)

        assert second == "Your code is 99."
        assert second_queries == 0

        assert_received {^ref,
                         %{
                           key: "product:verify_code",
                           kind: "sms",
                           part: :body,
                           code: :render_error
                         }}
      end)

      assert %{last_fallback_part: "body", last_fallback_code: "render_error"} =
               Repo.reload(override)
    end
  end
end
