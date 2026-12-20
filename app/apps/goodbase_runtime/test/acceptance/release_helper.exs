# Run only through release.sh against its private socket and a fresh cluster.
alias Boruta.Ecto.{Client, Token}
alias GoodBase.{Accounts, Oauth, Repo}
alias GoodBase.Accounts.User
alias GoodBase.Oauth.{GrantLifecycle, TokenResource}
alias GoodBase.Runtime.{Identity, Production}
alias GoodBase.Runtime.Local.Listener
alias GoodBase.Runtime.Production.{Collector, Operator, Reads, Release}
alias GoodBase.Runtime.Tracing.Manager
alias GoodBaseWeb.Endpoint
import Plug.Conn

"/tmp/gb-release." <> _ = path = System.fetch_env!("PGHOST")
true = File.exists?(Path.join(path, ".s.PGSQL.5432"))
true = File.exists?(Path.join(path, "data/postmaster.pid"))
Application.load(:goodbase_runtime)
Application.load(:goodbase)
false = Application.fetch_env!(:goodbase_runtime, :local_enabled)
nil = Application.spec(:goodbase_issues)
config = Application.fetch_env!(:goodbase, Repo) |> Keyword.delete(:url)

Application.put_env(
  :goodbase,
  Repo,
  Keyword.merge(config, socket_dir: path, username: "postgres", database: "postgres", port: 5432)
)

Logger.configure(level: :warning)
Application.put_env(:goodbase, PgFlow, false)
GoodBase.Release.migrate()
{:ok, _} = Application.ensure_all_started(:goodbase_runtime)

request = fn token, slug ->
  Plug.Test.conn(:get, "https://localhost/api/v1/runtime/production/nodes")
  |> put_req_header("authorization", "Bearer " <> token)
  |> put_req_header("x-goodbase-account", slug)
  |> put_req_header("x-runtime-deployment", "smoke")
  |> put_req_header("x-runtime-reason", "verification")
  |> Endpoint.call(Endpoint.init([]))
end

404 = request.("unused", "smoke").status
[] = Supervisor.which_children(GoodBase.Runtime.Supervisor)
{:ok, user} = Accounts.register_user(%{email: "runtime@example.com"})
user = user |> User.confirm_changeset() |> Repo.update!()
{:ok, account} = Accounts.create_account_with_owner(%{name: "Runtime fixture"}, user)
now = DateTime.utc_now(:second)

# The rows a completed PKCE login leaves behind. The browser flow itself needs HTTP.
client =
  Repo.insert!(%Client{
    name: "Smoke",
    secret: Base.encode16(:crypto.strong_rand_bytes(32)),
    redirect_uris: ["http://127.0.0.1/callback"],
    supported_grant_types: ["authorization_code", "refresh_token"],
    pkce: true,
    public_key: "unused",
    private_key: "unused",
    access_token_ttl: 3600,
    authorization_code_ttl: 60,
    id_token_ttl: 3600,
    refresh_token_ttl: 86_400
  })

grant =
  Repo.insert!(%GrantLifecycle{
    user_id: user.id,
    client_id: client.id,
    resource: Oauth.api_url(),
    scopes: ["api:read"]
  })

token = Base.encode16(:crypto.strong_rand_bytes(32))

Repo.insert!(%Token{
  type: "access_token",
  value: token,
  client_id: client.id,
  sub: user.id,
  scope: "api:read",
  expires_at: System.system_time(:second) + 3600
})

Repo.update!(
  Ecto.Changeset.change(TokenResource.get_by_value(token),
    resource: grant.resource,
    api_grant_id: grant.id,
    api_grant_generation: grant.generation
  )
)

reader = %{
  grant_id: grant.id,
  actor: :agent,
  rights: [:history],
  issued_at: now,
  until: DateTime.add(now, 600)
}

options = [
  enabled: true,
  policy_version: 1,
  deployment: "smoke",
  accounts: [%{id: account.id, readers: [reader], rules: []}]
]

for ddl <- [
      "CREATE ROLE smoke_operator LOGIN",
      "CREATE ROLE smoke_app LOGIN",
      "GRANT USAGE ON SCHEMA public TO smoke_app, smoke_operator",
      "GRANT INSERT ON runtime_ingress_denials TO smoke_app",
      "GRANT INSERT ON runtime_access_events TO smoke_app, smoke_operator",
      "GRANT SELECT, INSERT, UPDATE (generation, digest, enabled) ON runtime_policy_pins TO smoke_operator",
      "GRANT SELECT ON users, accounts, account_users, oauth_clients, oauth_tokens, oauth_api_grants, roles, role_permissions, account_user_roles, account_permissions TO smoke_app",
      "GRANT SELECT ON account_profiles, account_profile_config, account_profile_assignments, account_profile_overrides TO smoke_app",
      "GRANT SELECT, INSERT, UPDATE ON usage_windows, usage_receipts TO smoke_app",
      "GRANT SELECT, INSERT, UPDATE, DELETE ON runtime_nodes, runtime_quotas, runtime_incidents, runtime_incident_links TO smoke_app",
      "GRANT SELECT, UPDATE (lock_anchor) ON runtime_policy_pins TO smoke_app"
    ],
    do: Repo.query!(ddl)

:ok = Application.stop(:goodbase_runtime)
:ok = Supervisor.terminate_child(GoodBase.Supervisor, Repo)

Application.put_env(
  :goodbase,
  Repo,
  Keyword.put(Application.fetch_env!(:goodbase, Repo), :username, "smoke_app")
)

{:ok, _} = Supervisor.restart_child(GoodBase.Supervisor, Repo)
[["smoke_app"]] = Repo.query!("SELECT current_user").rows

as_operator = fn run ->
  {:ok, pid} = Repo.start_link(name: nil, username: "smoke_operator", pool_size: 1)
  previous = Repo.put_dynamic_repo(pid)

  try do
    [["smoke_operator"]] = Repo.query!("SELECT current_user").rows
    run.()
  after
    Repo.put_dynamic_repo(previous)
    Supervisor.stop(pid)
  end
end

{:ok, :applied} = as_operator.(fn -> Operator.provision(options, :absent) end)
{:error, :forbidden} = Operator.disable("smoke", 1)
[[true]] = Repo.query!("SELECT enabled FROM runtime_policy_pins FOR SHARE").rows

[[false]] =
  Repo.query!("SELECT has_column_privilege('runtime_policy_pins','enabled','UPDATE')").rows

:ok = Production.Audit.ready()

Application.put_env(:goodbase_runtime, Production, options)

Application.put_env(:goodbase_runtime, Release,
  trusted_tls: true,
  release_id: "smoke",
  cursor_key: :crypto.strong_rand_bytes(32)
)

{:ok, _} = Application.ensure_all_started(:goodbase_runtime)

await = fn condition ->
  true =
    Enum.any?(1..120, fn _ ->
      Process.sleep(50)
      condition.()
    end)
end

await.(fn -> is_pid(Process.whereis(Reads)) end)
for service <- [Listener, Identity, Manager], do: nil = Process.whereis(service)
true = is_pid(Process.whereis(Collector))
401 = request.("unused", "smoke").status
%{status: 200, resp_body: body} = request.(token, account.slug)
%{"data" => %{"nodes" => [_]}, "profile" => "production"} = Jason.decode!(body)
{:ok, :applied} = as_operator.(fn -> Operator.disable("smoke", 1) end)
true = request.(token, account.slug).status >= 400
await.(fn -> is_nil(Process.whereis(Reads)) and is_nil(Process.whereis(Collector)) end)
404 = request.(token, account.slug).status
IO.puts("Release passed with isolated role checks, authenticated discovery and revocation")
