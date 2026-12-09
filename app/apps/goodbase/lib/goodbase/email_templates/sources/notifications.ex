defmodule GoodBase.EmailTemplates.Sources.Notifications do
  @moduledoc """
  The notification emails: one notification sent at once
  (`GoodBase.Notifications.Emails`) and the digest
  (`GoodBase.Notifications.Digest`). Both get a footer with the settings and
  unsubscribe links after the template, which a template cannot remove.
  """
  @behaviour GoodBase.EmailTemplates.Source

  alias GoodBase.EmailTemplates.Template

  @dir Path.expand("../../../../priv/email_templates/notifications", __DIR__)
  @names ~w(immediate digest)

  for name <- @names, ext <- ~w(subject text html) do
    @external_resource Path.join(@dir, "#{name}.#{ext}.liquid")
  end

  @defaults Map.new(@names, &{&1, Template.read_defaults(@dir, &1)})

  @account %{"name" => "Acme Corp"}

  @impl true
  def key, do: "notifications"

  @impl true
  def name, do: "Notifications"

  @impl true
  def templates do
    [
      %Template{
        key: "notifications:immediate",
        label: "Notification",
        description:
          "One notification, sent as it happens. notification.subject and " <>
            "notification.text are what the notification's source wrote for email.",
        defaults: @defaults["immediate"],
        sample: %{
          "account" => @account,
          "kind" => %{"name" => "members:added", "label" => "Added to an account"},
          "notification" => %{
            "subject" => "Grace Hopper added you to Acme Corp",
            "text" =>
              "Grace Hopper added you to Acme Corp\n\n" <>
                "https://example.com/dashboard/accounts/acme-corp",
            "title" => "Grace Hopper added you to Acme Corp",
            "body" => nil,
            "url" => "https://example.com/dashboard/accounts/acme-corp"
          }
        }
      },
      %Template{
        key: "notifications:digest",
        label: "Notification digest",
        description:
          "The notifications of one account since the last digest, grouped by kind, " <>
            "at most 25 per kind (more counts the rest).",
        defaults: @defaults["digest"],
        sample: %{
          "account" => @account,
          "groups" => [
            %{
              "label" => "Added to an account",
              "count" => 1,
              "more" => 0,
              "items" => [
                %{
                  "title" => "Grace Hopper added you to Acme Corp",
                  "body" => nil,
                  "url" => "https://example.com/dashboard/accounts/acme-corp"
                }
              ]
            },
            %{
              "label" => "Your roles changed",
              "count" => 27,
              "more" => 25,
              "items" => [
                %{
                  "title" => "Your roles are now Admin",
                  "body" => "Grace Hopper changed them.",
                  "url" => "https://example.com/dashboard/accounts/acme-corp/users"
                },
                %{"title" => "Your roles are now Member", "body" => nil, "url" => nil}
              ]
            }
          ]
        }
      }
    ]
  end
end
