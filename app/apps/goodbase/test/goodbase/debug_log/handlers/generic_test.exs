defmodule GoodBase.DebugLog.Handlers.GenericTest do
  use ExUnit.Case, async: false

  import GoodBase.DebugLogFixtures

  alias GoodBase.DebugLog
  alias GoodBase.DebugLog.Handlers.Generic

  setup :isolate_registry

  test "events/0 is the registered captures" do
    assert Generic.events() == []
    :ok = DebugLog.register(capture: [[:my_app, :a, :stop]])
    assert Generic.events() == [[:my_app, :a, :stop]]
  end

  test "project/3 stores measurements and metadata" do
    assert {:ok, projection} = Generic.project([:my_app, :a, :stop], %{duration: 5}, %{id: 1})
    assert projection.data == %{"measurements" => %{duration: 5}, "metadata" => %{id: 1}}
  end

  test "project/3 takes the account and correlation ids from metadata" do
    assert {:ok, %{account_id: "acct", correlation_id: "corr"}} =
             Generic.project([:my_app, :a, :stop], %{}, %{
               account_id: "acct",
               correlation_id: "corr"
             })

    assert {:ok, %{account_id: nil, correlation_id: nil}} =
             Generic.project([:my_app, :a, :stop], %{}, %{})
  end

  test "the level is error for :exception and :error events and info otherwise" do
    assert {:ok, %{level: :error}} = Generic.project([:my_app, :a, :exception], %{}, %{})
    assert {:ok, %{level: :error}} = Generic.project([:my_app, :a, :error], %{}, %{})
    assert {:ok, %{level: :info}} = Generic.project([:my_app, :a, :stop], %{}, %{})
    assert {:ok, %{level: :info}} = Generic.project([:my_app, :error, :stop], %{}, %{})
  end
end
