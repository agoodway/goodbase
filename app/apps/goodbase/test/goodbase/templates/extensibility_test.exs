defmodule GoodBase.Templates.ExtensibilityTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.TestEnv
  alias GoodBase.{Authorization, EmailTemplates, Templates}
  alias GoodBase.Templates.{Liquid, Template}

  defmodule Source do
    def key, do: "tenant"
    def name, do: "Tenant"

    def templates,
      do: [
        %Template{
          key: "tenant:message",
          label: "Message",
          description: "Tenant message",
          kind: "sms",
          defaults: %{body: "Default"},
          account_scoped: true
        }
      ]
  end

  defmodule Filters do
    def caps(text), do: String.upcase(text)
  end

  test "account overrides compose with global defaults and respect tenant boundaries" do
    put_env_on_exit(:goodbase, :extra_template_sources, tenant: Source)
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    {:ok, scope} = Authorization.load_scope(user_scope_fixture(user), account)
    key = "tenant:message"
    opts = [account_id: account.id]
    assert {:error, :unauthorized} = Templates.save(key, %{body: "No"}, user)
    assert {:ok, _} = Templates.save(key, %{body: "Global"}, superadmin_fixture())
    assert {:error, :unauthorized} = Templates.save("accounts:login_link", %{}, scope, opts)

    assert {:error, :unauthorized} =
             Templates.save(key, %{}, scope, account_id: Ecto.UUID.generate())

    assert {:ok, _} = Templates.save(key, %{body: "Account"}, scope, opts)
    assert Templates.render(key, %{}, opts).body == "Account"
    assert Templates.render(key).body == "Global"
    assert :ok = Templates.reset(key, scope, opts)
    assert Templates.render(key, %{}, opts).body == "Global"
  end

  test "custom filters, layout assigns and delivery options" do
    put_env_on_exit(:goodbase, :extra_template_filters, app: Filters)
    assert {:ok, "HI"} = Liquid.render("{{ msg | caps }}", %{"msg" => "hi"}, strict: true)
    put_env_on_exit(:goodbase, EmailTemplates.Layout, extra_assigns: %{"brand" => "Acme"})

    assert {:ok, "Acme!"} =
             EmailTemplates.Layout.render("{{ brand }}{{ content }}", "!", "Subject")

    email =
      EmailTemplates.email("to@example.org", %{subject: "Hi", html_body: nil, text_body: "Hi"},
        reply_to: "ops@example.org",
        headers: [{"X-Ref", "ref"}]
      )

    assert email.reply_to == {"", "ops@example.org"}
    assert email.headers["X-Ref"] == "ref"
  end
end
