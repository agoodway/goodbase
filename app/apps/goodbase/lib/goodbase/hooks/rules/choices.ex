defmodule GoodBase.Hooks.RuleEngine.Choices do
  @moduledoc "Validator for the plugin catalog's choices extension. Only host-approved action IDs and versions are selectable."
  alias GoodBase.Hooks
  alias GoodBase.Hooks.RuleEngine.Adapter
  alias GoodBase.Hooks.Schema

  @doc "Includes hook contract versions in the package digest before binding callbacks."
  def normalize!(choices, definitions) do
    true = Schema.proper_list?(choices)

    choices
    |> Enum.map(fn %{"hook" => key, "id" => id, "version" => version} = row ->
      true =
        map_size(row) == 3 and Schema.key?(key) and Schema.id?(id) and Schema.positive?(version)

      Map.put(row, "hook_version", Map.fetch!(definitions, key).version)
    end)
    |> Enum.sort_by(& &1["id"])
  end

  @doc "Validates package declarations against an explicitly configured rule index."
  def validate!(provider, choices) do
    {Adapter, index} = Application.fetch_env!(:goodbase, Hooks) |> Keyword.fetch!(:rules)
    true = Schema.proper_list?(choices)
    true = Enum.uniq_by(choices, & &1["id"]) == choices
    Enum.map(choices, &validate_choice!(provider, &1, index)) |> Enum.sort_by(& &1["id"])
  end

  defp validate_choice!(
         provider,
         %{"hook" => key, "id" => id, "version" => version} = entry,
         index
       )
       when map_size(entry) == 3 do
    %{handler: h} = Map.fetch!(index, {key, id})
    true = h.action_provider == provider and h.action_version === version
    true = {key, {:plugin, provider}, id} in h.capabilities
    Map.put(entry, "hook_version", h.version)
  end
end
