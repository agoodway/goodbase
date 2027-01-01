defmodule GoodBase.Runtime.Production.ReleaseTest do
  use GoodBaseWeb.ConnCase, async: false
  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.{AccountsFixtures, Features, Repo, TestEnv}
  alias GoodBase.Runtime.{Identity, Production, SettingsSave}
  alias GoodBase.Runtime.Local.Listener
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Collector, Examples, Operator, Policy, Reads, Release}
  alias GoodBase.Runtime.Production.Storage.{Incident, NodeRegistration}
  alias GoodBase.Runtime.Tracing.Manager

  defmodule SendLive do
    use Phoenix.LiveView
    def render(assigns), do: ~H"<p>send</p>"
    def handle_event("send", _, socket), do: {:noreply, socket}
  end

  # A plugin's feature source whose unit names its own page event.
  defmodule PluginSource do
    @behaviour GoodBase.Features.Source

    def feature do
      %{
        id: "acme.units",
        units: [
          %{
            id: "acme.units.send",
            name: "Send an invoice",
            operations: ["acme.units.send"],
            entrypoints: [{SendLive, "send"}],
            outcomes: %{success: "the customer has it"}
          }
        ]
      }
    end
  end

  # members.add as a build would declare it after renaming its form component.
  defmodule RenamedMembers do
    @behaviour GoodBase.Features.Source

    alias GoodBaseWeb.Features.Members

    def feature do
      %{units: [unit | rest]} = feature = Members.feature()
      renamed = %{unit | entrypoints: [{GoodBaseWeb.AccountUserFormRenamed, "save"}]}
      %{feature | units: [renamed | rest]}
    end
  end

  setup :register_and_log_in_user

  setup context do
    session = SettingsSave.connect(context)
    rule = %{kind: :slow_liveview, id: "save", action: "settings.save", threshold_ms: 250}
    aliases = %{{"GoodBaseWeb.AccountSettingsLive", "save"} => "settings.save"}
    tenant = %{id: session.account.id, rules: [rule], aliases: aliases}

    policy = [
      enabled: true,
      deployment: Ecto.UUID.generate(),
      policy_version: 1,
      accounts: [tenant]
    ]

    opts = [trusted_tls: true, release_id: "test", cursor_key: :crypto.strong_rand_bytes(32)]
    TestEnv.put_env_on_exit(:goodbase_runtime, Production, policy)
    TestEnv.put_env_on_exit(:goodbase_runtime, Release, opts)
    %{session: session, policy: policy, opts: opts, tenant: tenant}
  end

  test "a mismatched alias map, missing TLS assertion or invalid cursor key fails closed", c do
    assert {:ok, :applied} = Operator.provision(c.policy, :absent)
    mismatch = Keyword.put(c.policy, :accounts, [%{c.tenant | aliases: %{}}])
    assert {:ok, original} = Policy.parse(c.policy)
    assert {:ok, changed} = Policy.parse(mismatch)
    refute Policy.pin(original) == Policy.pin(changed)

    for {policy, opts} <- [
          {mismatch, c.opts},
          {c.policy, Keyword.delete(c.opts, :trusted_tls)},
          {c.policy, Keyword.put(c.opts, :cursor_key, "bad")}
        ] do
      Application.put_env(:goodbase_runtime, Production, policy)
      Application.put_env(:goodbase_runtime, Release, opts)
      ref = Process.monitor(start_supervised!(Release, id: make_ref()))
      assert_receive {:DOWN, ^ref, :process, _, reason}, 2000
      assert reason in [:shutdown, :noproc]
      refute Process.whereis(Reads)
      refute Process.whereis(Collector)
    end
  end

  @tag capture_log: true
  test "a missed directory update recovers on the same boot", c do
    assert {:ok, :applied} = Operator.provision(c.policy, :absent)
    owner = start_supervised!(Release)
    reads = eventually(fn -> Process.whereis(Reads) end)
    registration = fn -> Repo.get_by!(NodeRegistration, deployment: c.policy[:deployment]) end
    first = registration.()

    Repo.query!("""
    CREATE FUNCTION pg_temp.skip_registration() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RETURN NULL; END $$
    """)

    Repo.query!("CREATE TRIGGER skip_registration BEFORE UPDATE ON runtime_nodes
                 FOR EACH ROW EXECUTE FUNCTION pg_temp.skip_registration()")
    send(owner, :heartbeat)
    :sys.get_state(owner)
    assert registration.().last_seen_at == first.last_seen_at

    Repo.query!("DROP TRIGGER skip_registration ON runtime_nodes")
    send(owner, :heartbeat)
    eventually(fn -> DateTime.after?(registration.().last_seen_at, first.last_seen_at) end)
    assert Process.whereis(Reads) == reads
    assert registration.().runtime_id == first.runtime_id
  end

  @tag capture_log: true
  test "a policy for all accounts records one created after boot and follows its status", c do
    policy =
      Keyword.merge(c.policy, accounts: :all, rules: c.tenant.rules, aliases: c.tenant.aliases)

    Application.put_env(:goodbase_runtime, Production, policy)
    assert {:ok, :applied} = Operator.provision(policy, :absent)
    owner = start_supervised!(Release)
    eventually(fn -> Process.whereis(Reads) end)
    slow_settings()

    new = SettingsSave.connect(c)
    SettingsSave.save(new)
    eventually(fn -> Repo.get_by(Incident, state: :sealed, account_id: new.account.id) end)
    assert Repo.aggregate(NodeRegistration, :count) == 1

    # Change only the row, so nothing but the renewal can tell the recorder.
    %{lease: lease} = :sys.get_state(owner)
    {:ok, parsed} = Policy.parse(policy)
    valid? = fn id -> Lease.valid?(lease, Policy.pin(parsed), id) end
    assert valid?.(new.account.id)

    for status <- [:suspended, :active] do
      Repo.update_all(from(a in Account, where: a.id == ^new.account.id), set: [status: status])
      send(lease, :renew)
      eventually(fn -> valid?.(new.account.id) == (status == :active) end)
      assert valid?.(c.tenant.id)
    end
  end

  @tag capture_log: true
  test "a real slow save seals once and revocation removes discovery and all collectors", c do
    assert {:ok, :applied} = Operator.provision(c.policy, :absent)
    [child] = Production.children()
    owner = start_supervised!(child)
    reads = eventually(fn -> Process.whereis(Reads) end)
    assert is_pid(Process.whereis(Collector))
    assert Repo.get_by!(NodeRegistration, deployment: c.policy[:deployment]).release_id == "test"
    for service <- [Identity, Listener, Manager], do: refute(Process.whereis(service))

    slow_settings()
    SettingsSave.save(c.session)

    incident =
      eventually(fn -> Repo.get_by(Incident, state: :sealed, account_id: c.tenant.id) end)

    assert incident.action == "settings.save"
    assert incident.evidence["db"]["observed_queries"] > 0
    refute Jason.encode!(incident.evidence) =~ "America/Chicago"

    ref = Process.monitor(owner)
    assert {:ok, :applied} = Operator.disable(c.policy[:deployment], 1)
    assert_receive {:DOWN, ^ref, :process, ^owner, :shutdown}, 5500
    eventually(fn -> not Process.alive?(reads) and is_nil(Process.whereis(Collector)) end)
    refute Process.whereis(Reads)
    assert Repo.get!(Incident, incident.id).state == :sealed
  end

  @tag capture_log: true
  test "a build that renamed a captured unit's module fails at boot and names the unit", c do
    on_exit(fn -> Features.publish!() end)
    policy = capture_policy(c, %{"members.add" => [slow_ms: 750]})
    assert {:ok, :applied} = Operator.provision(policy, :absent)
    Features.publish!(sources: [{"members", RenamedMembers}], strict: true)

    log =
      capture_log(fn ->
        ref = Process.monitor(start_supervised!(Release))
        assert_receive {:DOWN, ^ref, :process, _, :shutdown}, 2000
      end)

    assert log =~
             ~s(captured unit "members.add" declares the entry point {"GoodBaseWeb.AccountUserFormRenamed", "save"}, but that module isn't a LiveView or component)

    refute Process.whereis(Reads)
    assert Release.active() == :error
  end

  @tag capture_log: true
  test "a plugin's unit with entry points can be captured and the release boots", c do
    on_exit(fn -> Features.publish!() end)

    plugin =
      {"plugin acme.units feature_source units", PluginSource,
       %{id: "acme.units", app: :goodbase_runtime}}

    Features.publish!(sources: [{"members", GoodBaseWeb.Features.Members}, plugin], strict: true)
    capture = %{"acme.units.send" => [exceptions: true], "members.add" => [slow_ms: 750]}
    policy = capture_policy(c, capture)
    assert {:ok, :applied} = Operator.provision(policy, :absent)
    start_supervised!(Release)
    eventually(fn -> Process.whereis(Reads) end)

    assert {:ok, active} = Release.active()
    assert {:ok, settings} = Policy.account(active, Policy.pin(active), c.tenant.id)

    assert Policy.captures(settings) == %{
             "acme.units.send" => {"acme.units.send", 1},
             "members.add" => {"members.invite", 1}
           }

    assert settings.aliases[{inspect(SendLive), "send"}] == "acme.units.send"
  end

  @tag capture_log: true
  test "examples keep the booted policy after app env changes, and a stale pin is refused", c do
    policy = capture_policy(c, %{"members.add" => [slow_ms: 750]})
    {:ok, booted} = Policy.parse(policy)
    assert {:ok, :applied} = Operator.provision(policy, :absent)
    owner = start_supervised!(Release)
    eventually(fn -> Process.whereis(Reads) end)
    assert {:ok, %{digest: digest}} = active_pin()
    assert digest == Policy.pin(booted).digest

    superadmin = Scope.for_user(AccountsFixtures.superadmin_fixture())
    account = Repo.get!(Account, c.tenant.id)
    to = %{DateTime.utc_now() | second: 0, microsecond: {0, 0}}
    window = %{from: DateTime.add(to, -3600), to: to}
    search = fn -> Examples.search(superadmin, account, {"members.invite", 1}, %{}, window) end

    for env <- [
          [enabled: false],
          Keyword.merge(c.policy, policy_version: 2, limits: %{response_bytes: 1_024})
        ] do
      Application.put_env(:goodbase_runtime, Production, env)
      assert {:ok, %{digest: ^digest}} = active_pin()
      assert Examples.status({"members.invite", 1}) == :ok
      assert {:ok, %{captures?: true, limits: limits}} = search.()
      assert limits == Policy.limits(booted)
    end

    # The node keeps its policy, but the next read checks the pin and refuses.
    :sys.suspend(owner)
    assert {:ok, :applied} = Operator.disable(c.policy[:deployment], 1)
    assert {:error, :policy_unavailable} = search.()
    assert {:ok, %{digest: ^digest}} = active_pin()
    :sys.resume(owner)
  end

  test "Policy.parse is called only at boot and by Operator" do
    lib = Path.expand("../../../../lib", __DIR__)

    callers =
      for file <- Path.wildcard(Path.join(lib, "**/*.ex")),
          File.read!(file) =~ "Policy.parse(",
          do: Path.relative_to(file, lib)

    assert Enum.sort(callers) == [
             "goodbase/runtime/production/operator.ex",
             "goodbase/runtime/production/release.ex"
           ]
  end

  defp capture_policy(c, capture) do
    tenant = %{id: c.tenant.id, capture: capture}
    policy = Keyword.put(c.policy, :accounts, [tenant])
    Application.put_env(:goodbase_runtime, Production, policy)
    policy
  end

  defp active_pin do
    with {:ok, policy} <- Release.active(), do: {:ok, Policy.pin(policy)}
  end

  defp slow_settings do
    Repo.query!("""
    CREATE FUNCTION pg_temp.slow_settings() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN PERFORM pg_sleep(0.30); RETURN NEW; END $$
    """)

    Repo.query!("CREATE TRIGGER slow_settings BEFORE UPDATE OF time_zone ON accounts
      FOR EACH ROW EXECUTE FUNCTION pg_temp.slow_settings()")
  end

  defp eventually(fun, n \\ 150)
  defp eventually(_, 0), do: flunk("production transition timed out")

  defp eventually(fun, n) do
    fun.() ||
      (
        Process.sleep(20)
        eventually(fun, n - 1)
      )
  end
end
