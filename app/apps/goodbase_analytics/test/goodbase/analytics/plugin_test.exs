defmodule GoodBase.Analytics.PluginTest do
  use GoodBaseWeb.ConnCase, async: false
  alias GoodBase.Analytics.{Flows, Plugin}
  alias GoodBase.TestEnv

  test "admission preserves the bare selector and all four original step contracts" do
    assert %{"id" => "goodbase.analytics", "schema" => nil} = Plugin.manifest()

    assert [%{options: %{workload: :goodbase_analytics}}] =
             Enum.filter(Plugin.registrations(), &(&1.kind == :pgflow_group))

    assert length(Flows.configured()) == 4

    for {adapter, [scope: :installation]} <- Flows.definitions().flows do
      original = adapter.source().__pgflow_definition__()
      assert adapter.__pgflow_definition__() == %{original | module: adapter}

      for step <- original.steps do
        name = Map.fetch!(adapter.__authorized_steps__(), step.slug)
        assert adapter.__pgflow_handler__(step.slug) == Function.capture(adapter, name, 2)
      end
    end
  end

  test "queued steps and retries cannot run outside the admitted installation" do
    for adapter <- Flows.configured(), step <- adapter.__pgflow_definition__().steps do
      handler = adapter.__pgflow_handler__(step.slug)

      for attempt <- 1..2 do
        assert_raise RuntimeError, "PgFlow plugin authority unavailable", fn ->
          handler.(%{}, %{attempt: attempt})
        end
      end
    end
  end

  test "flow configuration admits only a unique subset of the pinned library flows" do
    source = GoodAnalytics.Flows.CreatePartitions
    TestEnv.put_env_on_exit(:goodbase_analytics, :flows, [source])
    assert [{Flows.CreatePartitions, [scope: :installation]}] = Flows.definitions().flows

    for invalid <- [[source, source], [String], false] do
      Application.put_env(:goodbase_analytics, :flows, invalid)
      assert_raise ArgumentError, &Flows.configured/0
    end
  end
end
