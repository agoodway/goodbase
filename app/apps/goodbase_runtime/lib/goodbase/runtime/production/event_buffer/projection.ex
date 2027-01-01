defmodule GoodBase.Runtime.Production.EventBuffer.Projection do
  @moduledoc """
  Public names for page events in production history.
  Only exact operator mappings from {view or component, event} supply aliases.
  """

  alias GoodBase.Runtime.Production.Fields

  @doc "Check operator-defined mappings from view and event pairs to public action names."
  def aliases?(aliases) when is_map(aliases) do
    Enum.all?(aliases, fn
      {{view, event}, action} ->
        Enum.all?([view, event, action], &(Fields.label?(&1) and &1 != "other"))

      _ ->
        false
    end)
  end

  def aliases?(_), do: false

  @doc "The operator's name for a page event, or \"other\"."
  def action(%{bindings: table, settings: key}, event),
    do: :ets.lookup_element(table, {:event, key, event}, 2, "other")
end
