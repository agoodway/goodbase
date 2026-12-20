defmodule GoodBase.MCP.AdminTools.Users do
  @moduledoc """
  Optional read-only superadmin MCP tools for searching and inspecting
  installation users and their account memberships (`GoodBase.Accounts`).

  Include this module in an admin MCP server's `components:`:

      defmodule MyApp.MCP.AdminServer do
        use GoodBase.MCP.Server,
          admin: true,
          name: "my-app-admin",
          version: "1.0.0",
          components: [GoodBase.MCP.AdminTools.Users]
      end

  All tools require `mcp:read` and a superadmin caller on `/admin/mcp`.
  Privileged user mutations (such as toggling `superadmin`, changing
  passwords, or starting browser impersonation) are intentionally omitted.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{AccountUser, Scope, User}
  alias GoodBase.Authorization.Role
  alias GoodBase.MCP.{Context, Result}

  access "list_users", scope: :read, superadmin: true

  tool "list_users",
       "Search installation users by email substring (case-insensitive), ordered by email, with each user's account count" do
    param(:query, :string,
      default: "",
      description:
        "Optional email substring to match (case-insensitive); omit or pass \"\" for all users"
    )

    param(:limit, :integer, default: 20, minimum: 1, maximum: 100)
    annotations(readOnlyHint: true)

    run(fn args, state ->
      with_superadmin(state, fn ->
        query = args.query |> String.replace(<<0>>, "")
        rows = Accounts.search_users(query, limit: args.limit)
        Result.ok(%{users: Enum.map(rows, &user_row/1)})
      end)
    end)
  end

  access "get_user", scope: :read, superadmin: true

  tool "get_user",
       "Fetch one user by id or exact email, including their account memberships and roles in each account" do
    param(:id, :string, description: "User UUID (provide either id or email, not both)")
    param(:email, :string, description: "Exact user email (provide either id or email, not both)")
    annotations(readOnlyHint: true)

    run(fn args, state ->
      with_superadmin(state, fn ->
        case lookup_user(args[:id], args[:email]) do
          {:ok, user} -> Result.ok(%{user: user_detail(user)})
          {:error, message} -> Result.error(message)
        end
      end)
    end)
  end

  defp with_superadmin(state, fun) do
    if Scope.superadmin?(Context.current().scope) do
      {:ok, fun.(), state}
    else
      {:ok, Result.error("Superadmin access is required"), state}
    end
  end

  defp lookup_user(nil, nil), do: {:error, "Provide id or email"}

  defp lookup_user(id, email) when is_binary(id) and is_binary(email),
    do: {:error, "Provide either id or email, not both"}

  defp lookup_user(id, nil) when is_binary(id) do
    case Accounts.get_user(id) do
      %User{} = user -> {:ok, user}
      nil -> {:error, "User not found"}
    end
  end

  defp lookup_user(nil, email) when is_binary(email) do
    email = String.trim(email)

    if email == "" or String.contains?(email, <<0>>) do
      {:error, "User not found"}
    else
      case Accounts.get_user_by_email(email) do
        %User{} = user -> {:ok, user}
        nil -> {:error, "User not found"}
      end
    end
  end

  defp user_row(%{user: %User{} = user, account_count: count}) do
    user
    |> user_summary()
    |> Map.put(:account_count, count)
  end

  defp user_summary(%User{} = user) do
    %{
      id: user.id,
      email: user.email,
      superadmin: user.superadmin,
      confirmed: not is_nil(user.confirmed_at),
      confirmed_at: user.confirmed_at,
      inserted_at: user.inserted_at,
      updated_at: user.updated_at
    }
  end

  defp user_detail(%User{} = user) do
    memberships = Accounts.list_user_memberships(user)

    user
    |> user_summary()
    |> Map.merge(%{
      account_count: length(memberships),
      memberships: Enum.map(memberships, &membership_map/1)
    })
  end

  defp membership_map(%AccountUser{} = membership) do
    %{
      account_id: membership.account.id,
      account_name: membership.account.name,
      account_slug: membership.account.slug,
      account_status: membership.account.status,
      joined_at: membership.inserted_at,
      roles: Enum.map(membership.roles, &role_map/1)
    }
  end

  defp role_map(%Role{} = role) do
    %{
      id: role.id,
      name: role.name,
      template_key: role.template_key
    }
  end
end
