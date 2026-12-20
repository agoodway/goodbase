defmodule GoodBaseWeb.CommandPalette.BuiltinTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBaseWeb.CommandPalette.{Builtin, Command, Context}

  setup do
    previous = Application.fetch_env(:goodbase_web, :admin_nav)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:goodbase_web, :admin_nav, value)
        :error -> Application.delete_env(:goodbase_web, :admin_nav)
      end
    end)

    :ok
  end

  test "returns Dashboard, Settings, and Sign out for a single-account user" do
    user = user_fixture()
    account = account_fixture(%{name: "Acme Corp"})
    account_user_fixture(user, account, :owner)

    ctx = %Context{scope: Scope.for_user(user), account: account}
    commands = Builtin.commands(ctx)

    assert Enum.all?(commands, &Command.valid?/1)
    assert Enum.map(commands, & &1.id) == ["dashboard", "settings", "sign-out"]

    dashboard = Enum.find(commands, &(&1.id == "dashboard"))
    assert dashboard.navigate == "/dashboard/accounts/#{account.slug}"

    settings = Enum.find(commands, &(&1.id == "settings"))
    assert settings.navigate == "/users/settings"

    sign_out = Enum.find(commands, &(&1.id == "sign-out"))
    assert sign_out.href == "/users/log-out"
    assert sign_out.method == :delete
  end

  test "lists Switch to entries for every other account the user belongs to" do
    user = user_fixture()
    acme = account_fixture(%{name: "Acme Corp"})
    globex = account_fixture(%{name: "Globex Industries"})
    other = account_fixture(%{name: "Unrelated Corp"})

    account_user_fixture(user, acme, :owner)
    account_user_fixture(user, globex, :member)

    # While viewing Acme: shows Globex, not Acme and not Unrelated
    commands = Builtin.commands(%Context{scope: Scope.for_user(user), account: acme})
    assert Enum.all?(commands, &Command.valid?/1)

    switches = Enum.filter(commands, &String.starts_with?(&1.id, "switch-account-"))
    assert Enum.map(switches, & &1.title) == ["Switch to Globex Industries"]
    assert Enum.map(switches, & &1.href) == ["/dashboard/accounts/#{globex.slug}"]
    refute Enum.any?(switches, &String.contains?(&1.title, other.name))

    # Outside an account (account: nil): shows both accounts and Dashboard -> /dashboard
    outside = Builtin.commands(%Context{scope: Scope.for_user(user), account: nil})
    dashboard = Enum.find(outside, &(&1.id == "dashboard"))
    assert dashboard.navigate == "/dashboard"

    outside_switches = Enum.filter(outside, &String.starts_with?(&1.id, "switch-account-"))

    assert MapSet.new(Enum.map(outside_switches, & &1.title)) ==
             MapSet.new(["Switch to Acme Corp", "Switch to Globex Industries"])
  end

  test "includes flattened :admin_nav entries for superadmins only" do
    Application.put_env(:goodbase_web, :admin_nav,
      users: [label: "Users", path: "/admin/users"],
      system: [
        label: "System",
        items: [
          debug_log: [label: "Debug log", path: "/admin/debug-log"],
          settings: [label: "Settings", path: "/admin/settings"]
        ]
      ]
    )

    admin = superadmin_fixture()
    commands = Builtin.commands(%Context{scope: Scope.for_user(admin), account: nil})
    assert Enum.all?(commands, &Command.valid?/1)

    admin_cmds = Enum.filter(commands, &(&1.group == "Admin"))

    assert Enum.map(admin_cmds, &{&1.title, &1.navigate, &1.subtitle}) == [
             {"Users", "/admin/users", nil},
             {"Debug log", "/admin/debug-log", "System"},
             {"Settings", "/admin/settings", "System"}
           ]

    regular = user_fixture()
    regular_cmds = Builtin.commands(%Context{scope: Scope.for_user(regular), account: nil})
    refute Enum.any?(regular_cmds, &(&1.group == "Admin"))
  end

  test "hides Settings and Admin entries while impersonating" do
    Application.put_env(:goodbase_web, :admin_nav, users: [label: "Users", path: "/admin/users"])

    admin = superadmin_fixture()
    target = user_fixture()
    acme = account_fixture(%{name: "Acme Corp"})
    globex = account_fixture(%{name: "Globex Industries"})
    account_user_fixture(admin, acme, :owner)
    account_user_fixture(admin, globex, :owner)
    account_user_fixture(target, acme, :member)

    impersonator = %{
      kind: :account,
      user: admin,
      account_user: nil,
      impersonation_id: Ecto.UUID.generate(),
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
    }

    scope = Scope.impersonate(Scope.for_user(admin), target, impersonator)
    commands = Builtin.commands(%Context{scope: scope, account: acme})

    assert Enum.all?(commands, &Command.valid?/1)
    refute Enum.any?(commands, &(&1.id == "settings"))
    refute Enum.any?(commands, &(&1.group == "Admin"))

    # During account impersonation, Switch to lists the real user's other accounts
    switches = Enum.filter(commands, &String.starts_with?(&1.id, "switch-account-"))
    assert Enum.map(switches, & &1.title) == ["Switch to Globex Industries"]
  end
end
