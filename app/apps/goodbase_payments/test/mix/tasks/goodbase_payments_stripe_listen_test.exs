defmodule Mix.Tasks.Goodbase.Payments.Stripe.ListenTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.TestEnv
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.Endpoint
  alias Mix.Tasks.Goodbase.Payments.Stripe.Listen

  @cli_secret "whsec_" <> Base.encode64("stripe-cli-secret")

  setup do
    TestEnv.put_env_on_exit(
      :goodbase_web,
      :webhook_receiver_plug,
      GoodBaseWeb.Webhooks.Inbound.Plug
    )

    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)

    admin = superadmin_fixture()
    %{admin: admin, scope: Scope.for_user(admin)}
  end

  defp stub_cli(opts \\ []) do
    test = self()
    version = Keyword.get(opts, :version, "stripe version 1.51.0")

    runner = fn "stripe", args, command_opts ->
      send(test, {:stripe, args})

      case args do
        ["version"] ->
          {version, 0}

        ["listen", "--print-secret"] ->
          {@cli_secret <> "\n", 0}

        ["listen", "--forward-thin-to" | _rest] ->
          {Enum.into(Keyword.get(opts, :output, []), command_opts[:into]), 0}
      end
    end

    TestEnv.put_env_on_exit(:goodbase_payments, Listen, runner: runner)
  end

  defp stripe_endpoints do
    Repo.all(from(ep in Endpoint, where: ep.handler == "stripe"))
  end

  test "does not rotate a secret when forwarding would hit a disabled receiver" do
    TestEnv.put_env_on_exit(:goodbase_web, :webhook_receiver_plug, nil)
    stub_cli()
    assert_raise Mix.Error, ~r/webhook_receiver_plug/, fn -> Listen.run([]) end
    assert stripe_endpoints() == []
  end

  test "the foreground listener hides signing secrets split across output chunks" do
    stub_cli(output: ["Ready: whs", "ec_abc123\n", "Received event\n"])
    output = ExUnit.CaptureIO.capture_io(fn -> Listen.run([]) end)
    assert output =~ "Received event"
    refute output =~ "whsec_abc123"
  end

  test "creates the stripe endpoint, stores the CLI secret, and forwards to its URL",
       %{admin: admin, scope: scope} do
    stub_cli()

    Listen.run(["--as", admin.email])

    [endpoint] = stripe_endpoints()
    assert endpoint.name == "Stripe"
    assert {:ok, %{secret: @cli_secret}} = Inbound.reveal_secret(scope, endpoint.id)

    url = Inbound.endpoint_url(endpoint)
    assert_received {:stripe, ["listen", "--forward-thin-to", ^url, "--thin-events", "*"]}
  end

  test "reuses an endpoint and leaves a matching secret alone", %{scope: scope} do
    stub_cli()

    {:ok, existing} =
      Inbound.create_endpoint(scope, %{
        "name" => "Mine",
        "handler" => "stripe",
        "secret" => @cli_secret
      })

    Listen.run([])

    assert [%Endpoint{id: id, updated_at: updated_at}] = stripe_endpoints()
    assert id == existing.id
    assert updated_at == existing.updated_at

    assert_received {:mix_shell, :info,
                     ["The endpoint already has the Stripe CLI signing secret."]}
  end

  test "replaces a different secret on the existing endpoint without overlap", %{scope: scope} do
    stub_cli()

    {:ok, existing} =
      Inbound.create_endpoint(scope, %{
        "name" => "Stripe",
        "handler" => "stripe",
        "secret" => "whsec_" <> Base.encode64("pasted-dashboard-secret")
      })

    Listen.run([])

    assert [%Endpoint{id: id}] = stripe_endpoints()
    assert id == existing.id

    assert {:ok, %{secret: @cli_secret, previous_secret: nil}} =
             Inbound.reveal_secret(scope, existing.id)
  end

  test "refuses a user who is not a superadmin" do
    stub_cli()
    user = user_fixture()

    assert_raise Mix.Error, ~r/is not a superadmin/, fn -> Listen.run(["--as", user.email]) end
    assert stripe_endpoints() == []
  end

  test "fails clearly when the stripe CLI is missing" do
    runner = fn "stripe", _args, _opts -> raise ErlangError, original: :enoent end
    TestEnv.put_env_on_exit(:goodbase_payments, Listen, runner: runner)

    assert_raise Mix.Error, ~r/not installed or not on PATH/, fn -> Listen.run([]) end
  end

  test "fails clearly when the stripe CLI is older than v1.51.0" do
    stub_cli(version: "stripe version 1.50.9")

    assert_raise Mix.Error, ~r/v1\.50\.9 is too old/, fn -> Listen.run([]) end
    refute_received {:stripe, ["listen" | _rest]}
    assert stripe_endpoints() == []
  end
end
