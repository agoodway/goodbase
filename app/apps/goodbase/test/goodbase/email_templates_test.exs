defmodule GoodBase.EmailTemplatesTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Cache, EmailTemplates}
  alias GoodBase.EmailTemplates.{Catalog, Layout}
  alias GoodBase.EmailTemplates.Template, as: LegacyEmailTemplate
  alias GoodBase.Templates.Override
  alias Nebulex.Event.CacheEntryEvent

  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end

  defp added_vars(account_name) do
    %{
      "user" => %{"email" => "ada@example.com"},
      "account" => %{"name" => account_name},
      "dashboard_url" => "https://example.test/dashboard/accounts/acme"
    }
  end

  describe "deliver/3" do
    test "uses the overridden parts and the defaults for the rest" do
      superadmin = superadmin_fixture()

      {:ok, _} =
        EmailTemplates.save(
          "accounts:added_to_account",
          %{"subject" => "Welcome to {{ account.name }}!"},
          superadmin
        )

      flush_emails()

      {:ok, email} =
        EmailTemplates.deliver("accounts:added_to_account", "ada@example.com", added_vars("Acme"))

      assert email.subject == "Welcome to Acme!"
      assert email.text_body =~ "You've been added to the Acme account."
      assert email.html_body =~ ~s(<a href="https://example.test/dashboard/accounts/acme">)
    end

    test "escapes variables in the HTML body only" do
      {:ok, email} =
        EmailTemplates.deliver(
          "accounts:added_to_account",
          "ada@example.com",
          added_vars(~s(Tom & "Jerry" <b>))
        )

      assert email.subject == ~s(You've been added to Tom & "Jerry" <b>)
      assert email.text_body =~ ~s(the Tom & "Jerry" <b> account)
      assert email.html_body =~ "the Tom &amp; &quot;Jerry&quot; &lt;b&gt; account"
      refute email.html_body =~ "<b>"
    end

    test "a part that fails to render falls back to its default and is recorded" do
      # Saving would refuse this; an older or edited row can still hold it.
      override =
        Repo.insert!(%Override{
          key: "accounts:added_to_account",
          parts: %{
            "subject" => "Hi {{ account.name | base64_decode }}",
            "text_body" => "Custom text for {{ account.name }}"
          }
        })

      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        "fallback-#{inspect(ref)}",
        EmailTemplates.fallback_event(),
        fn _event, _measurements, meta, _ -> send(test_pid, {ref, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("fallback-#{inspect(ref)}") end)

      {:ok, email} =
        EmailTemplates.deliver("accounts:added_to_account", "ada@example.com", added_vars("Acme"))

      assert email.subject == "You've been added to Acme"
      assert email.text_body == "Custom text for Acme"

      assert_received {^ref,
                       %{
                         key: "accounts:added_to_account",
                         kind: "email",
                         part: :subject,
                         code: :render_error
                       }}

      assert %{last_fallback_part: "subject", last_fallback_code: "render_error"} =
               Repo.reload(override)
    end
  end

  describe "layout" do
    setup do
      %{user: superadmin_fixture()}
    end

    test "wraps every HTML body, with the subject escaped and the content as is", %{user: user} do
      {:ok, _} =
        EmailTemplates.save_layout(
          %{
            "html_body" =>
              "<html><title>{{ subject }}</title><body><header>Acme</header>{{ content }}</body></html>"
          },
          user
        )

      {:ok, email} =
        EmailTemplates.deliver("accounts:added_to_account", "ada@example.com", added_vars("A&B"))

      assert email.html_body =~
               ~r{\A<html><title>You&#39;ve been added to A&amp;B</title><body><header>Acme</header><p>Hi ada@example.com,</p>}

      assert email.html_body =~ "the A&amp;B account.</p>"
      refute email.text_body =~ "Acme"
    end

    test "without an override, uses the default layout" do
      {:ok, email} =
        EmailTemplates.deliver("accounts:added_to_account", "ada@example.com", added_vars("Acme"))

      assert email.html_body =~ ~r/\A<!doctype html>/
      assert email.html_body =~ "<title>You&#39;ve been added to Acme</title>"
      assert email.html_body =~ "<p>Hi ada@example.com,</p>"
    end

    test "refuses a layout without {{ content }} or with an unknown variable", %{user: user} do
      assert {:error, changeset} =
               EmailTemplates.save_layout(%{"html_body" => "<p>{{ subject }}</p>"}, user)

      assert %{html_body: ["must output {{ content }}"]} = errors_on(changeset)

      assert {:error, changeset} =
               EmailTemplates.save_layout(%{"html_body" => "{{ brand }}{{ content }}"}, user)

      assert [message] = errors_on(changeset).html_body
      assert message =~ "Undefined variable brand"
      assert Repo.all(Override) == []
    end

    test "a layout equal to the default is not stored", %{user: user} do
      {:ok, _} = EmailTemplates.save_layout(%{"html_body" => "<main>{{ content }}</main>"}, user)

      source = String.replace(Layout.default(), "\n", "\r\n")
      assert {:ok, nil} = EmailTemplates.save_layout(%{"html_body" => source}, user)
      assert Repo.all(Override) == []
    end

    test "change_layout/2 preserves existing override when attrs omits html_body, clears on nil, and rejects non-binary",
         %{user: user} do
      layout_html = "<main>{{ content }}</main>"
      {:ok, override} = EmailTemplates.save_layout(%{"html_body" => layout_html}, user)

      preserved = EmailTemplates.change_layout(override)
      assert preserved.valid?
      assert Ecto.Changeset.get_field(preserved, :parts) == %{"html_body" => layout_html}

      cleared = EmailTemplates.change_layout(override, %{"html_body" => nil})
      assert cleared.valid?
      assert Ecto.Changeset.get_field(cleared, :parts) == %{}

      invalid = EmailTemplates.change_layout(override, %{"html_body" => 123})
      refute invalid.valid?
      assert %{html_body: ["is invalid"]} = errors_on(invalid)
    end

    test "a layout that fails to render falls back to the default and is recorded" do
      layout =
        Repo.insert!(%Override{
          key: Layout.key(),
          parts: %{"html_body" => "<main>{{ subject | base64_decode }}{{ content }}</main>"}
        })

      {:ok, email} =
        EmailTemplates.deliver("accounts:added_to_account", "ada@example.com", added_vars("Acme"))

      assert email.html_body =~ ~r/\A<!doctype html>/
      refute email.html_body =~ "<main>"

      assert %{last_fallback_part: "html_body", last_fallback_code: "render_error"} =
               Repo.reload(layout)
    end

    test "is not listed as an orphaned override", %{user: user} do
      {:ok, _} = EmailTemplates.save_layout(%{"html_body" => "<main>{{ content }}</main>"}, user)
      assert Enum.all?(EmailTemplates.list(), & &1.template)
    end
  end

  describe "save/3" do
    setup do
      %{user: superadmin_fixture()}
    end

    test "refuses an unknown variable, a bad tag and invalid syntax, naming the line", %{
      user: user
    } do
      assert {:error, changeset} =
               EmailTemplates.save(
                 "accounts:login_link",
                 %{
                   "subject" => "Hi {{ user.emial }}",
                   "text_body" => "line one\n{% render 'brand' %}",
                   "html_body" => "{% if url %}open"
                 },
                 user
               )

      errors = errors_on(changeset)
      assert [subject] = errors.subject
      assert subject =~ "user.emial"
      assert [text] = errors.text_body
      assert text =~ "2: {% render"
      assert [html] = errors.html_body
      assert html =~ "endif"
      assert Repo.all(Override) == []
    end

    test "refuses a subject that renders blank", %{user: user} do
      assert {:error, changeset} =
               EmailTemplates.save(
                 "accounts:login_link",
                 %{"subject" => "{% if false %}x{% endif %}"},
                 user
               )

      assert %{subject: ["renders blank"]} = errors_on(changeset)
    end

    test "a part equal to its default is not stored, and no stored part deletes the row", %{
      user: user
    } do
      {:ok, template, nil} = EmailTemplates.get("accounts:login_link")
      default_text = String.replace(template.defaults.text_body, "\n", "\r\n")

      {:ok, override} =
        EmailTemplates.save(
          "accounts:login_link",
          %{"subject" => "Your link", "text_body" => default_text},
          user
        )

      assert override.parts == %{"subject" => "Your link"}
      assert Override.part(override, :subject) == "Your link"
      assert Override.part(override, :text_body) == nil
      assert override.updated_by_id == user.id

      assert {:ok, nil} =
               EmailTemplates.save(
                 "accounts:login_link",
                 %{"subject" => template.defaults.subject},
                 user
               )

      assert Repo.all(Override) == []
    end

    test "an unknown key is not found", %{user: user} do
      assert {:error, :not_found} = EmailTemplates.save("accounts:nope", %{}, user)
    end
  end

  test "facade functions accept legacy GoodBase.EmailTemplates.Template structs" do
    user = superadmin_fixture()

    legacy = %LegacyEmailTemplate{
      key: "legacy:welcome",
      label: "Welcome",
      description: "Legacy struct test",
      defaults: %{
        subject: "Welcome {{ name }}",
        text_body: "Hello {{ name }}",
        html_body: "<p>Hello {{ name }}</p>"
      },
      sample: %{"name" => "Ada"}
    }

    assert %{subject: "Welcome {{ name }}", text_body: "Hello {{ name }}"} =
             EmailTemplates.sources(legacy, nil)

    changeset = EmailTemplates.change(legacy, nil, %{"subject" => "Hi {{ name }}!"})
    assert changeset.valid?

    rendered = EmailTemplates.preview(legacy, changeset)
    assert rendered.subject == "Hi Ada!"
    assert rendered.text_body == "Hello Ada"
    assert rendered.html_body =~ "<p>Hello Ada</p>"

    flush_emails()
    assert {:ok, email} = EmailTemplates.send_test(legacy, changeset, user)
    assert email.subject == "[Test] Hi Ada!"
  end

  test "list/0 shows every template, then overrides whose key left the catalog" do
    Repo.insert!(%Override{key: "gone:old", parts: %{"subject" => "x"}})

    listed = EmailTemplates.list()
    keys = for %{template: t} <- listed, t, do: t.key

    assert keys == Enum.map(Catalog.all(), & &1.key)
    assert %{template: nil, override: %Override{key: "gone:old"}} = List.last(listed)
  end

  test "every default renders against its sample in strict mode" do
    assert :ok = Catalog.validate!()
  end

  describe "caching" do
    setup do
      cache = Module.concat(__MODULE__, :"Cache#{System.unique_integer([:positive])}")
      start_supervised!({Cache, name: cache, bypass_mode: false})
      %{cache: cache, primary: Module.concat(cache, Primary), user: superadmin_fixture()}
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

    test "caches overrides and absent overrides across renders", %{cache: cache} do
      Cache.with_dynamic_cache(cache, fn ->
        {first, first_queries} =
          count_repo_queries(fn ->
            EmailTemplates.render("accounts:added_to_account", added_vars("Acme"))
          end)

        assert first.subject == "You've been added to Acme"
        assert first_queries == 2

        {second, second_queries} =
          count_repo_queries(fn ->
            EmailTemplates.render("accounts:added_to_account", added_vars("Beta"))
          end)

        assert second.subject == "You've been added to Beta"
        assert second_queries == 0
      end)
    end

    test "evicts template and layout overrides on save and reset", %{cache: cache, user: user} do
      Cache.with_dynamic_cache(cache, fn ->
        assert EmailTemplates.render("accounts:added_to_account", added_vars("Acme")).subject ==
                 "You've been added to Acme"

        {:ok, _} =
          EmailTemplates.save(
            "accounts:added_to_account",
            %{"subject" => "Welcome to {{ account.name }}!"},
            user
          )

        assert EmailTemplates.render("accounts:added_to_account", added_vars("Acme")).subject ==
                 "Welcome to Acme!"

        :ok = EmailTemplates.reset("accounts:added_to_account")

        assert EmailTemplates.render("accounts:added_to_account", added_vars("Acme")).subject ==
                 "You've been added to Acme"

        {:ok, _} =
          EmailTemplates.save_layout(
            %{"html_body" => "<main>{{ content }}</main>"},
            user
          )

        assert EmailTemplates.render("accounts:added_to_account", added_vars("Acme")).html_body =~
                 "<main>"

        :ok = EmailTemplates.reset(Layout.key())

        refute EmailTemplates.render("accounts:added_to_account", added_vars("Acme")).html_body =~
                 "<main>"
      end)
    end

    test "broadcasts invalidation over PubSub when saving an uncached override", %{
      cache: cache,
      primary: primary,
      user: user
    } do
      :ok = Cache.__primary__().subscribe!(primary, partition: 0)
      parent = self()

      task =
        Task.async(fn ->
          Sandbox.allow(GoodBase.Repo, parent, self())

          Cache.with_dynamic_cache(cache, fn ->
            {:ok, _} =
              EmailTemplates.save(
                "accounts:added_to_account",
                %{"subject" => "Hello {{ account.name }}"},
                user
              )
          end)
        end)

      Task.await(task)

      assert_receive %CacheEntryEvent{
        type: :deleted,
        target: {:key, {:template_override, "accounts:added_to_account"}}
      }
    end
  end
end
