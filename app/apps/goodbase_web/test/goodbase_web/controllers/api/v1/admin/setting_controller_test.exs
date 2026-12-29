defmodule GoodBaseWeb.Api.V1.Admin.SettingControllerTest do
  # Settings live in application config and a shared cache.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import OpenApiSpex.TestAssertions

  alias GoodBase.{Settings, TestEnv}
  alias GoodBase.Settings.{Cache, Setting}

  @path "/api/v1/admin/settings"

  defmodule Source do
    @behaviour GoodBase.Settings.Source
    @impl true
    def key, do: "fixture"
    @impl true
    def name, do: "Fixture"
    @impl true
    def settings do
      [
        %Setting{key: "fixture:pin", label: "Pin", type: :secret, default: "default-pin"},
        %Setting{key: "fixture:days", label: "Days", type: :integer, default: 7, min: 1},
        %Setting{
          key: "fixture:mode",
          label: "Mode",
          type: :string,
          default: "slow",
          options: [{"Slow", "slow"}, "fast"]
        },
        %Setting{
          key: "fixture:locked",
          label: "Locked",
          type: :string,
          default: "from-env",
          env: "GOODBASE_FIXTURE_LOCKED"
        }
      ]
    end
  end

  setup do
    TestEnv.put_env_on_exit(:goodbase, Settings, sources: [Source])
    System.put_env("GOODBASE_FIXTURE_LOCKED", "1")

    on_exit(fn ->
      System.delete_env("GOODBASE_FIXTURE_LOCKED")

      for key <- ~w(fixture:pin fixture:days fixture:mode auth:password_enabled
                    auth:magic_link_enabled),
          do: Cache.delete(key)
    end)

    {_key, token} = admin_api_key_fixture()
    %{token: token}
  end

  defp api(token), do: put_req_header(build_conn(), "authorization", "Bearer " <> token)

  defp change(token, body) do
    token
    |> api()
    |> put_req_header("content-type", "application/json")
    |> patch(@path, Jason.encode!(body))
  end

  test "lists settings by source and shows one", %{token: token} do
    all = token |> api() |> get(@path) |> json_response(200)
    assert_schema(all, "AdminSettingListResponse", GoodBaseWeb.ApiSpec.spec())
    assert "auth" in Enum.map(all["data"], & &1["key"])

    one = token |> api() |> get(@path, source: "fixture") |> json_response(200)
    assert [%{"name" => "Fixture", "settings" => [pin, days, mode, locked]}] = one["data"]

    assert %{"redacted" => true, "value" => "[REDACTED]", "default" => "[REDACTED]"} = pin
    assert %{"redacted" => false, "value" => 7, "origin" => "default"} = days
    assert mode["options"] == ["slow", "fast"]
    assert %{"locked" => true, "origin" => "env"} = locked

    shown = token |> api() |> get(@path <> "/fixture%3Adays") |> json_response(200)
    assert_schema(shown, "AdminSettingResponse", GoodBaseWeb.ApiSpec.spec())
    assert shown["data"] == days

    assert token |> api() |> get(@path <> "/fixture:nope") |> json_response(404)
    unknown = token |> api() |> get(@path, source: "nope") |> json_response(422)
    assert [message] = unknown["errors"]["source"]
    assert message =~ "fixture"
  end

  test "sets and resets together, and never returns a secret", %{token: token} do
    changed =
      token
      |> change(%{setting_values: %{"fixture:pin" => "new-pin", "fixture:days" => "14"}})
      |> json_response(200)

    assert_schema(changed, "AdminSettingsUpdateResponse", GoodBaseWeb.ApiSpec.spec())
    assert Settings.get("fixture:pin") == "new-pin"
    assert Settings.get("fixture:days") == 14
    refute inspect(changed) =~ "-pin"

    token
    |> change(%{setting_values: %{"fixture:mode" => "fast"}, reset: ["fixture:days"]})
    |> json_response(200)

    assert Settings.get("fixture:mode") == "fast"
    assert Settings.get("fixture:days") == 7
  end

  test "names every invalid setting and saves none", %{token: token} do
    body =
      token
      |> change(%{
        setting_values: %{
          "fixture:pin" => "new-pin",
          "fixture:days" => 0,
          "fixture:mode" => "other",
          "fixture:locked" => "x",
          "fixture:nope" => 1
        }
      })
      |> json_response(422)

    assert body["errors"] == %{
             "fixture:days" => ["must be at least 1"],
             "fixture:mode" => ["must be one of slow, fast"],
             "fixture:locked" => ["is locked by the GOODBASE_FIXTURE_LOCKED environment variable"],
             "fixture:nope" => ["is not a setting"]
           }

    assert Settings.get("fixture:pin") == "default-pin"

    assert %{"errors" => %{"fixture:locked" => [_]}} =
             token |> change(%{reset: ["fixture:locked"]}) |> json_response(422)
  end

  test "refuses changes that would lock everyone out, and saves none", %{token: token} do
    body =
      token
      |> change(%{
        setting_values: %{
          "fixture:days" => 30,
          "auth:password_enabled" => false,
          "auth:magic_link_enabled" => false
        }
      })
      |> json_response(422)

    assert body["errors"]["detail"] =~ "At least one ready login method"
    assert Settings.get("fixture:days") == 7
  end

  test "refuses a malformed body", %{token: token} do
    for {body, field} <- [
          {%{}, "detail"},
          {[], "detail"},
          {%{setting_values: []}, "setting_values"},
          {%{setting_values: nil}, "setting_values"},
          {%{reset: "fixture:days"}, "reset"},
          {%{reset: [1]}, "reset"},
          {%{setting_values: %{"fixture:days" => 9}, reset: ["fixture:days"]}, "fixture:days"}
        ] do
      assert %{"errors" => %{^field => _}} = token |> change(body) |> json_response(422)
    end

    assert Settings.get("fixture:days") == 7
  end

  test "keeps submitted values out of the request log" do
    body = %{"setting_values" => %{"fixture:pin" => "new-pin"}}
    refute inspect(Phoenix.Logger.filter_values(body)) =~ "new-pin"
  end

  test "accepts only an admin key with the scope" do
    superadmin = superadmin_fixture()
    {_key, read} = admin_api_key_fixture(superadmin, scopes: ["api:read"])
    {_key, write} = admin_api_key_fixture(superadmin, scopes: ["api:write"])
    person = oauth_access_token_fixture(superadmin)
    body = %{setting_values: %{"fixture:days" => 9}}

    for token <- [read, person], do: assert(token |> change(body) |> json_response(403))

    for token <- [write, person], path <- [@path, @path <> "/fixture:days"] do
      assert token |> api() |> get(path) |> json_response(403)
    end

    assert Settings.get("fixture:days") == 7
  end
end
