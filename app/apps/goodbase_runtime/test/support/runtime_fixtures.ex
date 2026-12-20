defmodule GoodBase.Runtime.Fixtures do
  @moduledoc "Test-owned generations without application registration or local transport."

  alias GoodBase.Runtime.Generation

  @doc "Starts a fresh generation under the calling test's supervisor."
  @spec start_generation!(keyword()) :: pid()
  def start_generation!(slots \\ []) do
    slots =
      Keyword.validate!(slots, [
        :identity,
        :process_refs,
        :workers,
        :observation,
        :tracing,
        :history
      ])

    slots = Keyword.put_new(slots, :workers, [Task.Supervisor])
    spec = Supervisor.child_spec({Generation, slots}, id: make_ref())
    ExUnit.Callbacks.start_supervised!(spec)
  end
end
