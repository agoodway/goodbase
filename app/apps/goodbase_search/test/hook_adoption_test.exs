defmodule GoodBase.Search.HookAdoptionTest do
  use ExUnit.Case, async: false
  import GoodBase.TestEnv
  alias GoodBase.Hooks
  alias GoodBase.SearchWeb.Palette
  alias GoodBaseWeb.CommandPalette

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
end
