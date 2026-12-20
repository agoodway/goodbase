defmodule GoodBaseWeb.CommandPalette.Builtin do
  @moduledoc """
  Goodbase's built-in command palette provider.

  Included first by default unless `config :goodbase_web, :command_palette,
  builtin: false` is set. Contributes navigation to Dashboard and Settings,
  account switching for every other account the user belongs to, `:admin_nav`
  links for superadmins, and Sign out.
  """

  @behaviour GoodBaseWeb.CommandPalette.Provider

  use GoodBaseWeb, :verified_routes

  alias GoodBase.AccountContext
  alias GoodBase.Accounts.Scope
  alias GoodBaseWeb.CommandPalette.{Command, Context}
  alias GoodBaseWeb.{Impersonating, Layouts}

  @impl true
  @spec commands(Context.t()) :: [Command.t()]
  def commands(%Context{scope: %Scope{user: user} = scope, account: account})
      when not is_nil(user) do
    go_to_commands(scope, account) ++
      switch_account_commands(scope, account) ++
      admin_commands(scope) ++
      account_commands()
  end

  def commands(_context), do: []

  defp go_to_commands(scope, account) do
    dashboard_path =
      if account, do: ~p"/dashboard/accounts/#{account.slug}", else: ~p"/dashboard"

    dashboard = %Command{
      id: "dashboard",
      title: "Dashboard",
      group: "Go to",
      icon: "hero-home-mini",
      keywords: ["home"],
      navigate: dashboard_path
    }

    settings =
      if Scope.impersonating?(scope) do
        []
      else
        [
          %Command{
            id: "settings",
            title: "Settings",
            group: "Go to",
            icon: "hero-cog-6-tooth-mini",
            keywords: ["profile", "password", "email", "account"],
            navigate: ~p"/users/settings"
          }
        ]
      end

    [dashboard | settings]
  end

  defp switch_account_commands(scope, current_account) do
    current_id = current_account && current_account.id
    user = Impersonating.base_scope(scope).user

    user
    |> AccountContext.list_user_accounts()
    |> Enum.reject(&(&1.id == current_id))
    |> Enum.map(fn other ->
      %Command{
        id: "switch-account-#{other.id}",
        title: "Switch to #{other.name}",
        group: "Switch account",
        icon: "hero-arrows-right-left-mini",
        keywords: [other.name, other.slug, "switch", "account"],
        href: ~p"/dashboard/accounts/#{other.slug}"
      }
    end)
  end

  defp admin_commands(scope) do
    if Scope.superadmin?(scope) do
      Enum.flat_map(Layouts.admin_nav_entries(), &admin_nav_to_commands/1)
    else
      []
    end
  end

  defp admin_nav_to_commands({:link, key, item}) do
    [
      %Command{
        id: "admin-#{key}",
        title: item[:label],
        group: "Admin",
        icon: "hero-wrench-screwdriver-mini",
        keywords: ["admin"],
        navigate: item[:path]
      }
    ]
  end

  defp admin_nav_to_commands({:group, _group_key, group}) do
    group_label = group[:label]

    Enum.map(group[:items], fn {key, item} ->
      %Command{
        id: "admin-#{key}",
        title: item[:label],
        subtitle: group_label,
        group: "Admin",
        icon: "hero-wrench-screwdriver-mini",
        keywords: ["admin", group_label],
        navigate: item[:path]
      }
    end)
  end

  defp account_commands do
    [
      %Command{
        id: "sign-out",
        title: "Sign out",
        group: "Account",
        icon: "hero-arrow-right-start-on-rectangle-mini",
        keywords: ["logout", "log out"],
        href: ~p"/users/log-out",
        method: :delete
      }
    ]
  end
end
