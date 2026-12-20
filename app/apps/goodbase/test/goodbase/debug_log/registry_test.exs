defmodule GoodBase.DebugLog.RegistryTest do
  use ExUnit.Case, async: false

  import GoodBase.DebugLogFixtures

  alias GoodBase.DebugLog
  alias GoodBase.DebugLog.{EchoHandler, RaisingHandler, Registry}
  alias GoodBase.DebugLog.Handlers.Generic

  setup :isolate_registry

  test "nothing is registered at first" do
    assert Registry.handlers() == []
    assert Registry.capture() == []
    assert DebugLog.events() == []
  end

  test "registrations accumulate across calls" do
    assert :ok = DebugLog.register(handlers: [EchoHandler])
    assert :ok = DebugLog.register(handlers: [RaisingHandler], capture: [[:my_app, :a, :stop]])
    assert :ok = DebugLog.register(capture: [[:my_app, :b, :stop]])

    assert Enum.sort(Registry.handlers()) == Enum.sort([EchoHandler, RaisingHandler, Generic])
    assert Registry.capture() == [[:my_app, :a, :stop], [:my_app, :b, :stop]]
  end

  test "registering the same thing twice is a no-op" do
    opts = [handlers: [EchoHandler], capture: [[:my_app, :a, :stop]], redact_keys: ["ssn"]]
    :ok = DebugLog.register(opts)
    before = {Registry.handlers(), Registry.capture(), Registry.redact_keys()}
    :ok = DebugLog.register(opts)

    assert {Registry.handlers(), Registry.capture(), Registry.redact_keys()} == before
  end

  test "handlers/0 includes the generic handler only with a capture" do
    :ok = DebugLog.register(handlers: [EchoHandler])
    refute Generic in Registry.handlers()

    :ok = DebugLog.register(capture: [[:my_app, :a, :stop]])
    assert Generic in Registry.handlers()
  end

  test "redact_keys/0 holds the defaults plus registered keys" do
    defaults = ~w(password secret token authorization cookie api_key session)
    assert Registry.redact_keys() == defaults

    :ok = DebugLog.register(redact_keys: ["ssn"])
    assert Registry.redact_keys() == defaults ++ ["ssn"]
  end

  test "events/0 returns the sorted stored names of registered events" do
    :ok = DebugLog.register(capture: [[:my_app, :mailer, :send, :stop]])
    assert DebugLog.events() == ["my_app.mailer.send.stop"]

    :ok = DebugLog.register(handlers: [EchoHandler], capture: [[:a, :b]])
    assert DebugLog.events() == ["a.b", "my_app.mailer.send.stop", "t.echo"]
  end

  test "event_name/1 joins the atoms with dots" do
    assert DebugLog.event_name([:my_app, :stripe, :request, :stop]) ==
             "my_app.stripe.request.stop"
  end

  describe "register/1 raises ArgumentError for" do
    test "an unknown key" do
      assert_raise ArgumentError, ~r/unknown/, fn -> DebugLog.register(handler: [EchoHandler]) end
    end

    test "a module that is not a handler" do
      assert_raise ArgumentError, ~r/events\/0 and project\/3/, fn ->
        DebugLog.register(handlers: [String])
      end

      assert_raise ArgumentError, fn -> DebugLog.register(handlers: [NoSuch.Module]) end
      assert_raise ArgumentError, fn -> DebugLog.register(handlers: ["EchoHandler"]) end
    end

    test "a malformed event" do
      for bad <- [[], :my_app, ["my_app", "stop"], [:my_app, 1], "my_app.stop"] do
        assert_raise ArgumentError, ~r/non-empty list of atoms/, fn ->
          DebugLog.register(capture: [bad])
        end
      end
    end

    test "the debug log's own events and Repo events" do
      for refused <- [
            [:goodbase, :debug_log, :dropped],
            [:goodbase, :debug_log],
            [:goodbase, :repo, :query]
          ] do
        assert_raise ArgumentError, ~r/refuses/, fn -> DebugLog.register(capture: [refused]) end
      end
    end

    test "a redact key that is not a non-empty string" do
      assert_raise ArgumentError, ~r/redact/, fn -> DebugLog.register(redact_keys: [:ssn]) end
      assert_raise ArgumentError, ~r/redact/, fn -> DebugLog.register(redact_keys: [""]) end
    end
  end

  test "a failed registration stores nothing" do
    assert_raise ArgumentError, fn ->
      DebugLog.register(handlers: [EchoHandler], capture: [[:goodbase, :repo, :query]])
    end

    assert Registry.handlers() == []
  end

  test "owner-scoped register and unregister cleanly tear down only that owner" do
    assert :ok = DebugLog.unregister(:absent_owner)
    assert :ok = DebugLog.register(capture: [[:unowned, :event]], redact_keys: ["keep_me"])

    assert :ok =
             DebugLog.register(
               owner: :plugin_a,
               handlers: [EchoHandler],
               capture: [[:plugin_a, :event]],
               redact_keys: ["secret_a"]
             )

    assert EchoHandler in Registry.handlers()
    assert [:plugin_a, :event] in Registry.capture()
    assert "secret_a" in Registry.redact_keys()

    assert :ok = DebugLog.unregister(:plugin_a)
    refute EchoHandler in Registry.handlers()
    refute [:plugin_a, :event] in Registry.capture()
    refute "secret_a" in Registry.redact_keys()
    assert [:unowned, :event] in Registry.capture()
    assert "keep_me" in Registry.redact_keys()
  end
end
