defmodule GoodBaseWeb.Api.V1.Admin.UserControllerTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import OpenApiSpex.TestAssertions

  alias GoodBase.Repo

  setup do
    {_key, token} = admin_api_key_fixture(scopes: ["api:read"])
    %{token: token, tag: "u#{System.unique_integer([:positive])}"}
  end

  defp fetch(token, path, params \\ %{}) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> get("/api/v1/admin/users" <> path, params)
  end

  defp emails(body), do: Enum.map(body["data"], & &1["email"])

  test "pages through every match once, even after a page's last user is deleted", %{
    token: token,
    tag: tag
  } do
    # Mixed case: the order and the cursor both ignore it.
    for name <- ~w(d B a C), do: user_fixture(%{email: "#{name}.#{tag}@example.com"})
    user_fixture(%{email: "other@#{tag}x.example.com"})
    search = ".#{tag}@"

    first = token |> fetch("", %{search: search, limit: 2}) |> json_response(200)
    assert_schema(first, "AdminUserListResponse", GoodBaseWeb.ApiSpec.spec())
    assert emails(first) == ["a.#{tag}@example.com", "B.#{tag}@example.com"]

    "B.#{tag}@example.com" |> GoodBase.Accounts.get_user_by_email() |> Repo.delete!()

    second =
      token
      |> fetch("", %{search: search, limit: 2, after: first["next_after"]})
      |> json_response(200)

    assert emails(second) == ["C.#{tag}@example.com", "d.#{tag}@example.com"]
    assert second["next_after"] == nil
  end

  test "refuses malformed list parameters", %{token: token} do
    cursor = fn term -> term |> Jason.encode!() |> Base.url_encode64(padding: false) end

    for {field, value} <- [
          {"limit", "0"},
          {"limit", "101"},
          {"limit", "5x"},
          {"search", <<0>>},
          {"after", "nope"},
          {"after", cursor.(["a@example.com", "not-a-uuid"])},
          {"after", cursor.([<<0>>, Ecto.UUID.generate()])},
          {"after", cursor.(%{})}
        ] do
      body = token |> fetch("", %{field => value}) |> json_response(422)
      assert body["errors"] == %{field => ["is invalid"]}
    end
  end

  test "shows a user by id or email with their accounts and roles", %{token: token} do
    # 16 bytes, which Ecto also accepts as a raw UUID.
    email = "short1@exampl.co"
    assert byte_size(email) == 16
    user = user_fixture(%{email: email})
    account = account_fixture()
    account_user_fixture(user, account, :member)

    for ref <- [user.id, email, String.upcase(email)] do
      body = token |> fetch("/" <> URI.encode_www_form(ref)) |> json_response(200)
      assert_schema(body, "AdminUserResponse", GoodBaseWeb.ApiSpec.spec())
      assert body["data"]["id"] == user.id

      assert [%{"account_slug" => slug, "roles" => [%{"name" => _}]}] =
               body["data"]["memberships"]

      assert slug == account.slug
    end

    for ref <- [Ecto.UUID.generate(), "nobody@example.com", "nope", "%00", "%00@x"] do
      assert token |> fetch("/" <> ref) |> json_response(404)
    end
  end

  test "accepts only an admin key with api:read" do
    superadmin = superadmin_fixture()
    {_key, write_only} = admin_api_key_fixture(superadmin, scopes: ["api:write"])

    for path <- ["", "/#{superadmin.id}"] do
      assert write_only |> fetch(path) |> json_response(403)
      assert superadmin |> oauth_access_token_fixture() |> fetch(path) |> json_response(403)
      assert build_conn() |> get("/api/v1/admin/users" <> path) |> json_response(401)
    end
  end
end
