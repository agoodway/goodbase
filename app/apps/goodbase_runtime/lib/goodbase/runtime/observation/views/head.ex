defmodule GoodBase.Runtime.Observation.Views.Head do
  @moduledoc "Optional first-join marker for the local recorder's root head slot."

  use Phoenix.Component

  alias GoodBase.Runtime.Observation.Views

  @doc "Only a running, explicitly enabled, named binding owner opts the browser in."
  @spec root_head(map()) :: Phoenix.LiveView.Rendered.t()
  def root_head(assigns) do
    ~H"""
    <meta :if={Process.whereis(Views)} name="gb-tab-tag" content="gb.runtime.tab" />
    """
  end
end
