defmodule GoodBase.Search.HookAdoptionTest do
  use ExUnit.Case, async: false
  import GoodBase.TestEnv
  alias GoodBase.Hooks
  alias GoodBase.SearchWeb.{ApiRouter, Palette}
  alias GoodBaseWeb.CommandPalette

  defmodule Bridge do
    def handlers do
      [CommandPalette.provider_handler(__MODULE__, "search.bridge", legacy: [{Palette, :search}])]
    end

    defdelegate call(invocation, data), to: CommandPalette
    defdelegate search(query, context), to: Palette
  end

  test "a native bridge can replace the named search provider only after disabling it" do
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    key = :extra_hook_providers
    put_env_on_exit(:goodbase, key, Application.get_env(:goodbase, key, []))
    merge_keyword_env(:goodbase, key, downstream: Bridge)
    assert :ok = Hooks.validate!()

    assert_raise ArgumentError,
                 ~r/search.bridge overlaps palette slot .*SearchWeb.Palette/,
                 &CommandPalette.validate!/0

    key = :extra_command_palette_providers
    put_env_on_exit(:goodbase_web, key, Application.fetch_env!(:goodbase_web, key))
    merge_keyword_env(:goodbase_web, key, search: false)
    assert :ok = CommandPalette.validate!()
    assert Bridge in CommandPalette.providers()
    refute Palette in CommandPalette.providers()
  end

  def commands(_), do: []

  test "the search hook keeps its named position and disappears when unregistered" do
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    assert {:ok, handlers} = Hooks.handlers("command_palette.providers")
    assert Enum.count(handlers, &(&1.id == "search.palette")) == 1

    put_env_on_exit(:goodbase_web, :extra_command_palette_providers,
      search: {:hook, "search.palette"},
      neighbor: __MODULE__
    )

    put_env_on_exit(:goodbase_web, :command_palette, providers: [CommandPalette.Context])

    assert CommandPalette.providers() == [
             CommandPalette.Builtin,
             Palette,
             __MODULE__,
             CommandPalette.Context
           ]

    providers = Application.fetch_env!(:goodbase, :extra_hook_providers)
    put_env_on_exit(:goodbase, :extra_hook_providers, Keyword.put(providers, :search, false))
    :ok = Hooks.validate!()

    assert CommandPalette.providers() == [
             CommandPalette.Builtin,
             __MODULE__,
             CommandPalette.Context
           ]
  end

  test "one search route and one palette provider survive legacy deduplication" do
    assert Enum.count(GoodBaseWeb.ApiRouter.routers(), &(&1 == ApiRouter)) == 1

    assert Enum.count(
             GoodBaseWeb.ApiRouter.routes(),
             &(&1.path == "/api/v1/search" and &1.verb == :post)
           ) == 1

    key = :extra_command_palette_providers
    put_env_on_exit(:goodbase_web, key, Application.fetch_env!(:goodbase_web, key))
    merge_keyword_env(:goodbase_web, key, downstream: __MODULE__)
    assert Enum.count(CommandPalette.providers(), &(&1 == Palette)) == 1
    merge_keyword_env(:goodbase_web, key, repeat: Palette)
    assert Enum.count(CommandPalette.providers(), &(&1 == Palette)) == 1
    merge_keyword_env(:goodbase_web, key, repeat: false, search: false)
    refute Palette in CommandPalette.providers()
    assert __MODULE__ in CommandPalette.providers()
  end
end
