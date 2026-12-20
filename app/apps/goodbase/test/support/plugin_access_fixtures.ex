defmodule GoodBase.PluginAccessFixtures do
  @moduledoc false
  alias GoodBase.Plugins.Administration

  def cycle!(scope, id, attrs) do
    {:ok, row} = Administration.get(scope, id)
    {:ok, disabled} = Administration.disable(scope, id, row.revision)
    {:ok, enabled} = Administration.enable(scope, id, attrs, disabled.revision)
    enabled
  end
end
