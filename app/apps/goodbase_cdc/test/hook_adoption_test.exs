defmodule GoodBase.CDC.HookAdoptionTest do
  use ExUnit.Case, async: false
  import GoodBase.TestEnv
  alias GoodBase.Authorization.Catalog
  alias GoodBase.CDC
  alias GoodBase.CDC.Triggers
  alias GoodBase.CDC.Triggers.Dispatch
  alias GoodBase.Hooks

  defmodule Neighbor do
    def key, do: "downstream"
    def name, do: "Downstream"
    def permissions, do: []
  end

  test "CDC stays off when only its permissions are registered" do
    refute CDC.config()[:enabled]
    assert [] = Supervisor.which_children(CDC.Supervisor)
    key = :extra_permission_features
    put_env_on_exit(:goodbase, key, Application.get_env(:goodbase, key, []))
    merge_keyword_env(:goodbase, key, cdc: CDC.Permissions, downstream: Neighbor)
    assert "cdc:manage" in Catalog.names()
    assert Enum.count(Catalog.features(), &(&1 == CDC.Permissions)) == 1

    merge_keyword_env(:goodbase, key, cdc: false)
    refute "cdc:manage" in Catalog.names()
    assert Neighbor in Catalog.features()
  end

  test "only the trigger dispatcher takes ownership of a configured trigger destination" do
    put_env_on_exit(:goodbase_cdc, CDC, enabled: true, reader: false)
    put_env_on_exit(:goodbase_cdc, :extra_destinations, triggers: Triggers)
    put_env_on_exit(:goodbase_cdc, Triggers, enabled: true, mode: :observe)
    assert [Dispatch] == Dispatch.children(CDC.config())
    runtime = Hooks.build_runtime!()

    for {_key, handlers} <- runtime.catalog.handlers, handler <- handlers do
      refute Application.get_application(handler.provider) == :goodbase_cdc
      refute Application.get_application(handler.callback) == :goodbase_cdc
    end

    Application.put_env(:goodbase_cdc, :extra_destinations, [])
    assert [] == Dispatch.children(CDC.config())
  end
end
