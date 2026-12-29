defmodule GoodBaseWeb.Api.V1.Admin.FeatureFlagControllerTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import OpenApiSpex.TestAssertions

  alias GoodBase.{FeatureFlags, TestEnv}
  alias GoodBase.FeatureFlags.{Definition, Rollout}

  @path "/api/v1/admin/feature-flags"

  defmodule Source do
    @behaviour GoodBase.FeatureFlags.Source
    @impl true
    def key, do: "fixture"
    @impl true
    def name, do: "Fixture"
    @impl true
    def flags, do: [%Definition{name: "declared", description: "From the product", owner: "web"}]
  end

  setup do
    TestEnv.put_env_on_exit(:goodbase, FeatureFlags, sources: [Source])
    {_key, token} = admin_api_key_fixture()
    {:ok, flag} = FeatureFlags.create_flag(%{name: "checkout", description: "Old"})
    %{token: token, flag: flag}
  end

  defp call(token, method, path, body \\ nil) do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")

    dispatch(conn, @endpoint, method, path, body && Jason.encode!(body))
  end

  defp flag!(conn, status \\ 200) do
    body = json_response(conn, status)
    assert_schema(body, "AdminFeatureFlagResponse", GoodBaseWeb.ApiSpec.spec())
    body["data"]
  end

  test "creates, lists, describes, switches and deletes flags", %{token: token} do
    created = token |> call(:post, @path, %{name: "declared"}) |> flag!(201)
    assert %{"enabled" => false, "description" => "From the product"} = created
    {:ok, _} = FeatureFlags.delete_flag(elem(FeatureFlags.get_flag_by_name("declared"), 1))

    list = token |> call(:get, @path) |> json_response(200)
    assert_schema(list, "AdminFeatureFlagListResponse", GoodBaseWeb.ApiSpec.spec())

    assert %{"id" => nil, "status" => "unconfigured", "owner" => "web"} =
             Enum.find(list["data"], &(&1["name"] == "declared"))

    assert %{"status" => "unregistered"} = Enum.find(list["data"], &(&1["name"] == "checkout"))

    described = token |> call(:patch, @path <> "/checkout", %{description: "New"}) |> flag!()
    assert described["description"] == "New"

    assert %{"enabled" => true} =
             token |> call(:put, @path <> "/checkout/enabled", %{enabled: true}) |> flag!()

    assert FeatureFlags.enabled?("checkout")
    assert token |> call(:delete, @path <> "/checkout") |> response(204) == ""
    assert token |> call(:get, @path <> "/checkout") |> json_response(404)
    refute FeatureFlags.enabled?("checkout")
  end

  test "sets and clears a rollout", %{token: token} do
    path = @path <> "/checkout/rollout"

    set = token |> call(:put, path, %{type: "accounts", percentage: 12.5}) |> flag!()
    assert set["rollout"] == %{"type" => "accounts", "basis_points" => 1250, "percentage" => 12.5}

    for {body, field} <- [
          {%{type: "accounts"}, "percentage"},
          {%{type: "users", percentage: 100}, "percentage"},
          {%{type: "users", percentage: 0}, "percentage"},
          {%{type: "nope", percentage: 5}, "type"},
          {%{}, "type"}
        ] do
      assert %{"errors" => %{^field => [_]}} =
               token |> call(:put, path, body) |> json_response(422)
    end

    cleared = token |> call(:put, path, %{type: "none"}) |> flag!()
    assert cleared["rollout"] == %{"type" => "none", "basis_points" => nil, "percentage" => nil}
  end

  test "overrides win in the documented order and can be cleared", %{token: token} do
    account = account_fixture(%{slug: "acme-flags"})
    user = user_fixture(%{email: "flags.user@example.com"})
    account_user_fixture(user, account, :member)
    base = @path <> "/checkout"

    evaluate = fn query ->
      body = token |> call(:get, base <> "/evaluation?" <> query) |> json_response(200)
      assert_schema(body, "AdminFeatureFlagEvaluationResponse", GoodBaseWeb.ApiSpec.spec())
      {body["data"]["enabled"], body["data"]["reason"]}
    end

    both = "account=acme-flags&user=flags.user%40example.com"
    set = fn path, on? -> token |> call(:put, base <> path, %{enabled: on?}) |> flag!() end
    clear = fn path -> token |> call(:delete, base <> path) |> flag!() end

    assert evaluate.(both) == {false, "default"}

    flag = set.("/groups/active_accounts", true)
    assert [%{"key" => "active_accounts", "enabled" => true}] = flag["groups"]
    assert evaluate.(both) == {true, "group:active_accounts:true"}

    flag = set.("/accounts/acme-flags", false)
    assert [%{"slug" => "acme-flags", "enabled" => false}] = flag["accounts"]
    assert evaluate.(both) == {false, "account_override:false"}

    flag = set.("/users/flags.user%40example.com", true)
    assert [%{"email" => "flags.user@example.com", "enabled" => true}] = flag["users"]
    assert evaluate.(both) == {true, "user_override:true"}
    assert evaluate.("account=acme-flags") == {false, "account_override:false"}

    assert clear.("/users/flags.user%40example.com")["users"] == []
    assert clear.("/accounts/acme-flags")["accounts"] == []
    assert clear.("/groups/active_accounts")["groups"] == []
    assert evaluate.(both) == {false, "default"}
    # Clearing twice is not an error.
    assert clear.("/groups/active_accounts")["groups"] == []
  end

  test "evaluation reports the rollout score and a missing flag", %{token: token} do
    account = account_fixture(%{slug: "scored"})
    score = Rollout.score("checkout", :account, account.id)

    token
    |> call(:put, @path <> "/checkout/rollout", %{type: "accounts", percentage: 50})
    |> flag!()

    body =
      token |> call(:get, @path <> "/checkout/evaluation?account=scored") |> json_response(200)

    assert body["data"]["score"] == score
    assert body["data"]["enabled"] == score < 5000

    missing = token |> call(:get, @path <> "/nope/evaluation") |> json_response(200)
    assert %{"enabled" => false, "reason" => "missing"} = missing["data"]
  end

  test "names what is invalid or missing", %{token: token} do
    for {method, path, body, status, errors} <- [
          {:post, "", %{name: "Bad Name"}, 422, "name"},
          {:post, "", %{name: "checkout"}, 422, "name"},
          {:post, "", %{name: "nul", description: <<0>>}, 422, "description"},
          {:post, "", %{name: 1}, 422, "name"},
          {:patch, "/checkout", %{}, 422, "description"},
          {:put, "/checkout/enabled", %{enabled: "yes"}, 422, "enabled"},
          {:put, "/checkout/groups/nope", %{enabled: true}, 422, "group_key"},
          {:put, "/checkout/groups/active_accounts", %{}, 422, "enabled"},
          {:get, "/checkout/evaluation?account=nope", nil, 422, "account"},
          {:get, "/checkout/evaluation?user=%00", nil, 422, "user"}
        ] do
      assert %{"errors" => %{^errors => [_ | _]}} =
               token |> call(method, @path <> path, body) |> json_response(status)
    end

    for {path, detail} <- [
          {"/checkout/accounts/nope", "No such account"},
          {"/checkout/users/nope@example.com", "No such user"},
          {"/checkout/users/%00", "No such user"},
          {"/nope/groups/active_accounts", "Not Found"}
        ],
        {method, body} <- [put: %{enabled: true}, delete: nil] do
      assert token |> call(method, @path <> path, body) |> json_response(404) ==
               %{"errors" => %{"detail" => detail}}
    end
  end

  test "lists the groups a flag can target", %{token: token} do
    body = token |> call(:get, "/api/v1/admin/feature-flag-groups") |> json_response(200)
    assert_schema(body, "AdminFeatureFlagGroupListResponse", GoodBaseWeb.ApiSpec.spec())
    assert "active_accounts" in Enum.map(body["data"], & &1["key"])
  end

  test "accepts only an admin key with the scope" do
    superadmin = superadmin_fixture()
    {_key, read} = admin_api_key_fixture(superadmin, scopes: ["api:read"])
    {_key, write} = admin_api_key_fixture(superadmin, scopes: ["api:write"])
    person = oauth_access_token_fixture(superadmin)
    flag = @path <> "/checkout"

    reads = [@path, flag, flag <> "/evaluation", "/api/v1/admin/feature-flag-groups"]

    writes =
      [
        {:post, @path},
        {:patch, flag},
        {:delete, flag},
        {:put, flag <> "/enabled"},
        {:put, flag <> "/rollout"}
      ] ++
        for path <- ~w(/accounts/a /users/a@b /groups/active_accounts),
            method <- [:put, :delete],
            do: {method, flag <> path}

    for path <- reads, token <- [write, person] do
      assert token |> call(:get, path) |> json_response(403)
    end

    for {method, path} <- writes, token <- [read, person] do
      assert token |> call(method, path, %{enabled: true}) |> json_response(403)
    end

    assert {:ok, %{enabled: false}} = FeatureFlags.get_flag_by_name("checkout")
  end
end
