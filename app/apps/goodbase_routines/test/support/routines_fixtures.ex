defmodule GoodBase.RoutinesFixtures.OneStepFlow do
  @moduledoc "A one-step flow for tests that need a run but not the examples."

  use PgFlow.Flow

  @flow queue: :routines_one_step, max_attempts: 1, base_delay: 1, timeout: 30

  step :echo do
    fn input, _ctx -> input end
  end
end

defmodule GoodBase.RoutinesFixtures.TestApp.Actions.Echo do
  @moduledoc "An action under a namespace only registry tests configure."

  use Jido.Action, name: "echo", description: "Returns its params", schema: []

  @impl true
  def run(params, _context), do: {:ok, params}
end
