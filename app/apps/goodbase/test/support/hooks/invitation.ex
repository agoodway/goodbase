defmodule GoodBase.HooksFixtures.Invitation do
  @moduledoc false
  def install!(opts) do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, GoodBase.Hooks, opts)
    :ok = GoodBase.Hooks.validate!()
    GoodBase.Hooks.runtime()
  end
end
