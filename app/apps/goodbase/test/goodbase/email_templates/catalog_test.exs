defmodule GoodBase.EmailTemplates.CatalogTest do
  use ExUnit.Case, async: false

  alias GoodBase.EmailTemplates.{Catalog, Template}
  alias GoodBase.EmailTemplates.Sources.{Accounts, Notifications}

  defmodule ExtraSource do
    @behaviour GoodBase.EmailTemplates.Source

    @impl true
    def key, do: "extra"

    @impl true
    def name, do: "Extra"

    @impl true
    def templates do
      [
        %Template{
          key: "extra:ping",
          label: "Ping",
          description: "A test template.",
          sample: %{"name" => "Ada"},
          defaults: %{
            subject: "Hi {{ name }}",
            text_body: "Hello {{ name }}",
            html_body: "<p>Hello {{ name }}</p>"
          }
        }
      ]
    end
  end

  defmodule UserSource do
    @behaviour GoodBase.EmailTemplates.Source

    @impl true
    def key, do: "user_app"

    @impl true
    def name, do: "User app"

    @impl true
    def templates do
      [
        %Template{
          key: "user_app:welcome",
          label: "Welcome",
          description: "User app welcome.",
          sample: %{"name" => "Ada"},
          defaults: %{
            subject: "Welcome {{ name }}",
            text_body: "Welcome {{ name }}",
            html_body: "<p>Welcome {{ name }}</p>"
          }
        }
      ]
    end
  end

  test "extra_email_template_sources merges independently of user sources and skips false/nil" do
    original_extra = Application.get_env(:goodbase, :extra_email_template_sources)
    original_cfg = Application.get_env(:goodbase, GoodBase.EmailTemplates)

    on_exit(fn ->
      if is_nil(original_extra),
        do: Application.delete_env(:goodbase, :extra_email_template_sources),
        else: Application.put_env(:goodbase, :extra_email_template_sources, original_extra)

      if is_nil(original_cfg),
        do: Application.delete_env(:goodbase, GoodBase.EmailTemplates),
        else: Application.put_env(:goodbase, GoodBase.EmailTemplates, original_cfg)
    end)

    Application.put_env(:goodbase, :extra_email_template_sources,
      ext: ExtraSource,
      disabled: false,
      unset: nil
    )

    Application.put_env(:goodbase, GoodBase.EmailTemplates, sources: [UserSource])

    assert Catalog.sources() == [Accounts, Notifications, ExtraSource, UserSource]
    assert Catalog.validate!() == :ok

    Application.put_env(:goodbase, :extra_email_template_sources, bad: Accounts)
    assert_raise ArgumentError, ~r/always present/, &Catalog.validate!/0
  end
end
