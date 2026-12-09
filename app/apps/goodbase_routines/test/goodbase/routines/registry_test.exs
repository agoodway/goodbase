defmodule GoodBase.Routines.RegistryTest do
  use ExUnit.Case, async: false

  alias GoodBase.Routines.Example.Actions.{Greet, StartGreetingFlow}
  alias GoodBase.Routines.Example.Agents.GreeterAgent
  alias GoodBase.Routines.Example.Flows.GreetingFlow
  alias GoodBase.Routines.Registry
  alias GoodBase.RoutinesFixtures.TestApp.Actions.Echo

  @examples [apps: [:goodbase_routines], namespaces: [GoodBase.Routines.Example]]

  defp configure(config) do
    original = Application.get_env(:goodbase_routines, Registry)
    Application.put_env(:goodbase_routines, Registry, config)

    on_exit(fn ->
      if original,
        do: Application.put_env(:goodbase_routines, Registry, original),
        else: Application.delete_env(:goodbase_routines, Registry)
    end)
  end

  test "discovers flows, actions and agents by namespace" do
    configure(@examples)

    assert Registry.flows() == [GreetingFlow]
    assert Registry.actions() == [Greet, StartGreetingFlow]
    assert Registry.agents() == [GreeterAgent]
    assert Registry.jobs() == []
  end

  test "looks modules up by the name MCP callers use" do
    configure(@examples)

    assert Registry.fetch_flow("example_greeting") == {:ok, GreetingFlow}
    assert Registry.fetch_action("greet") == {:ok, Greet}
    assert Registry.fetch_agent("greeter") == {:ok, GreeterAgent}
    assert Registry.fetch_action("nope") == :error
  end

  test "nothing is discovered with the defaults" do
    configure([])

    assert Registry.flows() == []
    assert Registry.actions() == []
    assert Registry.agents() == []
  end

  test "a namespace is searched only in the configured apps" do
    configure(apps: [:goodbase_routines], namespaces: [GoodBase.RoutinesFixtures.TestApp])
    assert Registry.actions() == [Echo]

    configure(apps: [:goodbase_web], namespaces: [GoodBase.RoutinesFixtures.TestApp])
    assert Registry.actions() == []
  end

  test "an explicit list replaces discovery and drops modules of the wrong kind" do
    configure(@examples ++ [actions: [Greet, GreetingFlow, NoSuchModule]])

    assert Registry.actions() == [Greet]
    assert Registry.flows() == [GreetingFlow]
  end
end
