defmodule GoodBase.Routines.Example.GreetingFlowTest do
  @moduledoc "EXAMPLE, safe to delete with lib/goodbase/routines/example/."
  use ExUnit.Case, async: true

  alias GoodBase.Routines.Example.Flows.GreetingFlow

  test "the greet step runs the Jido action and shout uses its output" do
    greeted = GreetingFlow.__pgflow_handler__(:greet).(%{"name" => "Ada"}, %{})
    assert greeted == %{message: "Hello, Ada!"}

    # pgflow stores output as JSON, so the next step sees string keys.
    deps = %{"greet" => greeted |> Jason.encode!() |> Jason.decode!()}
    assert GreetingFlow.__pgflow_handler__(:shout).(deps, %{}) == %{message: "HELLO, ADA!"}
  end
end
