defmodule GoodBaseWeb.HookAdoption.WebTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  alias GoodBase.{Hooks, TestEnv}
  alias GoodBaseWeb.CommandPalette
  alias GoodBaseWeb.CommandPalette.{Builtin, Command, Context}

  @behaviour Hooks.Provider

  setup do
    TestEnv.put_env_on_exit(:goodbase_web, :extra_command_palette_providers, [])
    TestEnv.put_env_on_exit(:goodbase_web, :command_palette, [])
  end

  test "keeps the first usable occurrence in built-in, named, then configured order" do
    TestEnv.merge_keyword_env(:goodbase_web, :extra_command_palette_providers,
      disabled: false,
      extra: [Command, nil, [Builtin, Command], 123]
    )

    TestEnv.merge_keyword_env(:goodbase_web, :command_palette,
      providers: [MissingProvider, Context, Command]
    )

    log =
      capture_log(fn ->
        assert CommandPalette.providers() == [Builtin, Command, Context]
      end)

    assert log =~ "skipping invalid provider 123"
    assert log =~ "skipping unloaded provider MissingProvider"
  end

  test "keeps empty, malformed and disabled configurations distinct" do
    TestEnv.merge_keyword_env(:goodbase_web, :command_palette, builtin: false)
    assert CommandPalette.providers() == []
    TestEnv.merge_keyword_env(:goodbase_web, :command_palette, providers: Command)

    assert capture_log(fn -> assert CommandPalette.providers() == [] end) =~
             "expected :providers list"

    TestEnv.merge_keyword_env(:goodbase_web, :command_palette,
      enabled: false,
      providers: [Command]
    )

    assert CommandPalette.providers() == []
    TestEnv.put_env_on_exit(:goodbase_web, :extra_command_palette_providers, :invalid)

    assert_raise ArgumentError,
                 "extra_command_palette_providers must be a keyword list",
                 &CommandPalette.providers/0
  end

  @impl true
  def handlers do
    [
      CommandPalette.provider_handler(__MODULE__, "fixture.fast", priority: -5),
      CommandPalette.provider_handler(__MODULE__, "fixture.again", priority: 200)
    ]
  end

  def commands(%Context{scope: scope}) do
    send(scope.assigns.test, {:commands, self(), scope})
    [%Command{id: "first", title: "First", navigate: "/"}]
  end

  def search(query, %Context{scope: scope}) do
    send(scope.assigns.test, {:search, self(), query, scope})
    []
  end

  defmodule Slow do
    @behaviour GoodBase.Hooks.Provider

    @impl true
    def handlers, do: [CommandPalette.provider_handler(__MODULE__, "fixture.slow")]

    def search(_, _) do
      receive do
        :finish -> []
      end
    end
  end

  defmodule Invalid do
    def handlers,
      do: [
        %{CommandPalette.provider_handler(__MODULE__, "fixture.invalid") | callback: __MODULE__}
      ]

    def call(_, _), do: raise("unexpected dispatch")
  end

  defmodule Bridge do
    def handlers do
      [
        CommandPalette.provider_handler(__MODULE__, "fixture.bridge",
          legacy: [{Builtin, :commands}]
        )
      ]
    end

    defdelegate call(invocation, data), to: CommandPalette
    defdelegate commands(context), to: Builtin
  end

  defmodule WrongID do
    def handlers do
      [
        CommandPalette.provider_handler(__MODULE__, "fixture.wrong",
          legacy: [{Builtin, :commands}]
        )
      ]
    end

    def call(_, _), do: {:ok, [%{"provider_id" => "fixture.slow"}]}
  end

  describe "installation contributions" do
    setup do
      previous = Hooks.runtime()
      on_exit(fn -> :persistent_term.put(Hooks, previous) end)

      unless CommandPalette in Hooks.sources() do
        register(:extra_hook_sources, CommandPalette)
      end

      register(:extra_hook_providers, [Slow, __MODULE__])
      Hooks.validate!()
    end

    test "a bridge coexists with unrelated native reads but conflicts with its original" do
      TestEnv.merge_keyword_env(:goodbase, :extra_hook_providers, bridge: Bridge)
      Hooks.validate!()
      assert_raise ArgumentError, ~r/fixture.bridge.*slot 0.*Builtin/, &CommandPalette.validate!/0

      TestEnv.merge_keyword_env(:goodbase_web, :command_palette, builtin: false)
      assert :ok = CommandPalette.validate!()
      assert CommandPalette.providers() == [__MODULE__, Bridge, Slow]
    end

    test "a bridge cannot select a different provider and legacy entries survive" do
      TestEnv.merge_keyword_env(:goodbase_web, :command_palette,
        builtin: false,
        providers: [Command]
      )

      TestEnv.merge_keyword_env(:goodbase, :extra_hook_providers, wrong_id: WrongID)
      Hooks.validate!()

      assert capture_log(fn -> assert CommandPalette.providers() == [Command] end) =~
               "unexpected provider IDs"
    end

    test "rejects a foreign callback before it can run in the caller" do
      TestEnv.merge_keyword_env(:goodbase, :extra_hook_providers, invalid_palette: Invalid)
      Hooks.validate!()

      assert_raise ArgumentError,
                   ~r/fixture.invalid.*provider_handler/,
                   &CommandPalette.validate!/0

      assert_raise ArgumentError,
                   ~r/fixture.invalid.*provider_handler/,
                   &CommandPalette.providers/0
    end

    test "appends in hook order even at negative priority and honors runtime switches" do
      assert CommandPalette.providers() == [Builtin, __MODULE__, Slow]
      TestEnv.merge_keyword_env(:goodbase_web, :extra_command_palette_providers, extra: Command)
      TestEnv.merge_keyword_env(:goodbase_web, :command_palette, providers: [Context, Command])
      assert CommandPalette.providers() == [Builtin, Command, Context, __MODULE__, Slow]
      TestEnv.merge_keyword_env(:goodbase_web, :command_palette, enabled: false)
      assert CommandPalette.providers() == []
    end

    test "rejects overlap before dispatch at boot and after legacy config changes" do
      TestEnv.merge_keyword_env(:goodbase_web, :command_palette,
        builtin: false,
        providers: [__MODULE__]
      )

      assert_raise ArgumentError, ~r/fixture.fast.*slot 0.*WebTest/, &CommandPalette.validate!/0
      assert_raise ArgumentError, ~r/fixture.fast.*slot 0.*WebTest/, &CommandPalette.providers/0
    end

    test "provider reads keep their scope, task indices and cancellation protocol" do
      TestEnv.merge_keyword_env(:goodbase_web, :command_palette,
        builtin: false,
        providers: [Command]
      )

      event = [:goodbase, :hooks, :dispatch, :stop]
      ref = :telemetry_test.attach_event_handlers(self(), [event])
      on_exit(fn -> :telemetry.detach(ref) end)
      account = %GoodBase.Accounts.Account{id: Ecto.UUID.generate()}
      scope = %GoodBase.Accounts.Scope{account: account, assigns: %{test: self()}}
      context = %Context{scope: scope, account: account}
      assert [%{key: "cmd:1:first"}] = CommandPalette.load_commands(context)

      assert_received {^event, ^ref, _,
                       %{key: "command_palette.providers", account_id: nil, outcome: :ok}}

      refute_received {^event, ^ref, _, %{key: "command_palette.providers"}}
      assert_received {:commands, worker, ^scope}
      assert worker != self()
      refute_received {:commands, _, _}

      handles = CommandPalette.start_search("  term  ", context, self(), 9, timeout: 50)
      on_exit(fn -> CommandPalette.cancel_searches(handles) end)
      assert [%{index: 1, pid: fast}, %{index: 2, pid: slow}] = handles
      assert_receive {:search, ^fast, "term", ^scope}, 1000
      assert_receive {:command_palette_search_result, 9, 1, []}, 1000
      assert_receive {:command_palette_search_timeout, 9, 2, ^slow}, 1000
      ref = Process.monitor(slow)
      CommandPalette.cancel_searches(handles)
      assert_receive {:DOWN, ^ref, :process, ^slow, _}
    end
  end

  defp register(key, modules) do
    TestEnv.put_env_on_exit(:goodbase, key, Application.get_env(:goodbase, key, []))
    TestEnv.merge_keyword_env(:goodbase, key, palette_test: modules)
  end
end
