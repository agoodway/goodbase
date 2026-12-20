# Script for populating the database. You can run it as:
#
#     mix run priv/repo/seeds.exs
#
# Creates a confirmed superadmin user with a password and two accounts they
# belong to. Running it again leaves existing data alone.

GoodBase.CatalogContributions.with_installation!(fn ->
  alias GoodBase.Accounts
  alias GoodBase.Repo

  # Idempotent: the MCP scopes (and the local client in dev) must exist.
  :ok = GoodBase.Oauth.Provisioning.provision()

  email = "user@example.com"
  password = "password1234password1234"

  user =
    if existing = Accounts.get_user_by_email(email) do
      IO.puts("Seeds already present, skipping.")
      existing
    else
      {:ok, user} = Accounts.register_user(%{email: email})
      {:ok, {user, _expired_tokens}} = Accounts.update_user_password(user, %{password: password})

      user =
        user
        |> Ecto.Changeset.change(%{confirmed_at: NaiveDateTime.utc_now(:second)})
        |> Repo.update!()

      {:ok, _acme} = Accounts.create_account_with_owner(%{name: "Acme Corp"}, user)
      {:ok, _globex} = Accounts.create_account_with_owner(%{name: "Globex Industries"}, user)

      IO.puts("Seeds created.")
      IO.puts("  User: #{email} / #{password} (superadmin)")
      IO.puts("  Accounts: Acme Corp (owner), Globex Industries (owner)")
      user
    end

  # The seeded user operates the installation, so they can open /admin.
  {:ok, _user} = Accounts.set_superadmin(user, true)

  GoodBase.Seeds.run_user_seeds()
end)
