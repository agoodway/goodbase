defmodule GoodBase.NotificationsFixtures do
  @moduledoc """
  Test helpers for notifications, and `FixtureSource`, a stand-in for a user
  app's notification source.
  """

  @doc """
  Inserts a notification row directly, bypassing `notify/4`'s filtering.
  `attrs` may set any column, such as `inserted_at` or `kind`.
  """
  @spec notification_fixture(map(), map(), map()) :: GoodBase.Notifications.Notification.t()
  def notification_fixture(user, account, attrs \\ %{}) do
    row =
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          account_id: account.id,
          user_id: user.id,
          kind: "fixture:ping",
          params: %{},
          in_app: :immediate,
          email: :off,
          inserted_at: DateTime.utc_now()
        },
        Map.new(attrs)
      )

    {1, _} = GoodBase.Repo.insert_all(GoodBase.Notifications.Notification, [row])
    GoodBase.Repo.get!(GoodBase.Notifications.Notification, row.id)
  end

  @doc "Configures APNs with an ephemeral key and a local Req adapter for a synchronous test."
  @spec configure_apns() :: JOSE.JWK.t()
  def configure_apns do
    key = JOSE.JWK.generate_key({:ec, "P-256"})
    {_, pem} = JOSE.JWK.to_pem(key)

    GoodBase.TestEnv.put_env_on_exit(:goodbase, GoodBase.Notifications.APNs,
      environment: :sandbox,
      topic: "test.app",
      team_id: "team",
      key_id: "test-key",
      private_key: pem,
      req_options: [adapter: GoodBase.FakeAPNs]
    )

    JOSE.JWK.to_public(key)
  end

  @doc "Appends `FixtureSource` to the configured sources (called from the test helpers)."
  @spec install_fixture_source() :: :ok
  def install_fixture_source do
    config = Application.get_env(:goodbase, GoodBase.Notifications, [])
    sources = Keyword.get(config, :sources, [])

    unless __MODULE__.FixtureSource in sources do
      Application.put_env(
        :goodbase,
        GoodBase.Notifications,
        Keyword.put(config, :sources, sources ++ [__MODULE__.FixtureSource])
      )
    end

    :ok
  end

  @doc "Uses `TestLinks` for email links (the goodbase app's tests run without the web app)."
  @spec install_test_links() :: :ok
  def install_test_links do
    config = Application.get_env(:goodbase, GoodBase.Notifications, [])

    Application.put_env(
      :goodbase,
      GoodBase.Notifications,
      Keyword.put(config, :links, __MODULE__.TestLinks)
    )
  end

  defmodule TestLinks do
    @moduledoc "Fixed links for notification emails in goodbase tests."
    @behaviour GoodBase.Notifications.Links

    @impl true
    def absolute_url(path), do: "https://example.test" <> path

    @impl true
    def settings_url(account), do: "https://example.test/settings/#{account.slug}"

    @impl true
    def unsubscribe_url(user_id, account_id, kind),
      do: "https://example.test/unsubscribe/#{user_id}/#{account_id}/#{kind}"

    @impl true
    def digest_unsubscribe_url(user_id, account_id),
      do: "https://example.test/unsubscribe-digest/#{user_id}/#{account_id}"
  end

  defmodule FailingMailerAdapter do
    @moduledoc "A Swoosh adapter whose every delivery fails."
    use Swoosh.Adapter

    @impl true
    def deliver(_email, _config), do: {:error, :boom}
  end

  defmodule FixtureSource do
    @moduledoc "Stands in for a user app's source; `fixture:restricted_ping` needs `fixture:restricted`."

    @behaviour GoodBase.Notifications.Source

    alias GoodBase.Notifications.Kind

    @impl true
    def key, do: "fixture"

    @impl true
    def name, do: "Fixture"

    @impl true
    def kinds do
      [
        %Kind{
          name: "fixture:ping",
          label: "Ping",
          description: "A test ping.",
          defaults: %{in_app: :immediate, email: :immediate}
        },
        %Kind{
          name: "fixture:restricted_ping",
          label: "Restricted ping",
          description: "A test ping for holders of fixture:restricted.",
          permission: "fixture:restricted",
          defaults: %{in_app: :immediate, email: :immediate}
        }
      ]
    end

    @impl true
    def render(%{params: %{"raise" => true}}, _scope), do: raise("fixture render failure")

    def render(notification, scope) do
      %{
        title: "Ping #{notification.params["n"]}",
        body: nil,
        path: "/dashboard/accounts/#{scope.account.slug}"
      }
    end
  end
end
