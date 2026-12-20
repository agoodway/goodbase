defmodule GoodBase.Runtime.SettingsSave do
  @moduledoc "Connected settings scenario with independent functional assertions."

  import ExUnit.Assertions
  import GoodBase.AccountsFixtures
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Runtime.{Development, Fixtures, Identity}

  @endpoint GoodBaseWeb.Endpoint
  @app Path.expand("../../../..", __DIR__)
  @view "GoodBaseWeb.AccountSettingsLive"

  def start_recorder(_) do
    [{_, slots}] = Development.children()

    slots
    |> Keyword.delete(:listener)
    |> Keyword.put(:identity, [{Identity, app_dir: @app}])
    |> Fixtures.start_generation!()

    :ok
  end

  def connect(%{conn: conn, user: user}) do
    account =
      account_fixture(%{name: "Runtime private fixture #{System.unique_integer([:positive])}"})

    account_user_fixture(user, account, :admin)
    tag = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    path = "/dashboard/accounts/#{account.slug}/settings"
    {:ok, view, _} = conn |> put_connect_params(%{"_gb_tab" => tag}) |> live(path)
    assert has_element?(view, ~s|#account-time-zone-combobox[data-selected='["Etc/UTC"]']|)
    %{account: account, view: view, selector: %{"tab" => tag, "view" => @view, "event" => "save"}}
  end

  def save(%{account: account, view: view}) do
    view
    |> element("#account-settings-form")
    |> render_submit(%{"account" => %{"time_zone" => "America/Chicago"}})

    assert render(view) =~ "Account settings saved."
    assert Accounts.get_account(account.id).time_zone == "America/Chicago"

    assert has_element?(
             view,
             ~s|#account-time-zone-combobox[data-selected='["America/Chicago"]']|
           )
  end
end
