# Run from rehearse.sh against its disposable database, outside the SQL sandbox.
alias GoodBase.{Accounts, AuthorizationFixtures, Hooks, Plugins, Repo}
alias GoodBase.Hooks.{Context, DeliverJob, DeliveryAdapter, Live}
alias GoodBase.Plugins.{Activation, Reconciler}

:test = Mix.env()
"p2a_" <> _ = branch = System.fetch_env!("BRANCH_DB")
dir = Path.join([System.fetch_env!("GOODBASE_TEST_PACKAGES"), "acme_settings", "package"])
ebin = Path.join(Path.dirname(dir), "smoke_ebin")
File.mkdir_p!(ebin)
true = Code.prepend_path(ebin)

{:ok, modules, _} =
  Kernel.ParallelCompiler.compile_to_path(Path.wildcard(Path.join(dir, "lib/*.ex")), ebin,
    return_diagnostics: true
  )

:ok = :application.load({:application, :acme_settings, [vsn: ~c"1.1.0", modules: modules]})
Code.require_file("shop/lib/adapter.ex", __DIR__)
Application.load(:goodbase)
id = "acme.settings"

Application.put_env(:goodbase, Plugins,
  admitted: [
    %{
      id: id,
      app: :acme_settings,
      entry: AcmeSettings.Plugin,
      activation: :account,
      adapter: Shop.Adapter,
      grants: ["settings.notify"]
    }
  ]
)

Application.put_env(:goodbase, Hooks,
  sources: [GoodBase.HooksFixtures.Settings],
  activation: {Activation, nil},
  delivery: {DeliveryAdapter, with_effect: &Activation.with_local_effect/3}
)

{:ok, _} = Application.ensure_all_started(:goodbase)
true = Repo.config()[:database] == "goodbase_#{branch}_test"
true = is_pid(Process.whereis(Live))
Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
Process.register(self(), Shop.Adapter)
%{user: user, account: account} = AuthorizationFixtures.member_with_template_role("owner")
scope = AuthorizationFixtures.account_scope_fixture(user, account)

attrs = %{
  contract_id: Plugins.catalog().by_id[id].contract_id,
  settings_version: 1,
  capabilities: ~w(defaults updated receipt invited),
  settings: %{},
  secret_refs: %{}
}

{:ok, _} = Activation.enable(scope, id, attrs, 0)
%{children: 2} = Reconciler.repair()
ctx = Context.account!(scope)

{:ok, %{"time_zone" => "Europe/Paris"} = data} =
  Hooks.filter(ctx, "accounts.settings.defaults", %{"time_zone" => "Etc/UTC"})

{:ok, :staged} =
  Repo.transact(fn ->
    :ok = Hooks.emit(ctx, "accounts.settings.updated", data)
    {:ok, :staged}
  end)

receive do
  {:settings, ^data} -> :ok
after
  5000 -> raise "missing live settings update"
end

{:ok, member} = Accounts.invite_user_to_account(scope, "#{Ecto.UUID.generate()}@example.com", [])

receive do
  {:invited, a, %{"account_user_id" => m}} when a == account.id and m == member.id -> :ok
after
  5000 -> raise "missing live invitation"
end

{:ok, _} =
  PgFlow.start_link(
    repo: Repo,
    cron_backend: :disabled,
    jobs: [DeliverJob],
    min_poll_interval: 50,
    max_poll_interval: 100
  )

query = """
SELECT output->'hooks_deliver'->>'outcome'
FROM pgflow.runs
WHERE flow_slug='hooks_deliver' AND input->'context'->>'account_id'=$1
  AND input->'event'->'data'->>'account_user_id'=$2
"""

true =
  Enum.any?(1..100, fn _ ->
    Process.sleep(100)
    Repo.query!(query, [account.id, member.id], log: false).rows == [["ok"]]
  end)

{:ok, _} = Activation.disable(scope, id, 1)
%{children: 0} = Reconciler.repair()
IO.puts("Packaged live and durable invitation delivery passed")
