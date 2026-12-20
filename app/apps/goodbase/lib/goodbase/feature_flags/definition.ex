defmodule GoodBase.FeatureFlags.Definition do
  @moduledoc """
  Declarative metadata for a feature flag registered by a
  `GoodBase.FeatureFlags.Source`.

  Definitions are strictly advisory: they surface flags in `/admin/feature-flags`
  and MCP tools, pre-fill descriptions when creating flags, and track optional
  ownership and sunset dates. A flag declared here still evaluates to `false`
  (`:missing`) until explicitly created and enabled in Postgres.
  """

  @enforce_keys [:name]
  defstruct [:name, :description, :owner, :sunset_on, :source]

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t() | nil,
          owner: String.t() | nil,
          sunset_on: Date.t() | nil,
          source: String.t() | nil
        }

  @doc """
  Builds a `%Definition{}` from a keyword list or map, normalizing atom `:name`
  values to strings.
  """
  @spec new(keyword() | map()) :: t()
  def new(attrs) when is_list(attrs) or is_map(attrs) do
    map = Map.new(attrs)
    name = normalize_name(Map.fetch!(map, :name))

    %__MODULE__{
      name: name,
      description: Map.get(map, :description),
      owner: Map.get(map, :owner),
      sunset_on: Map.get(map, :sunset_on),
      source: Map.get(map, :source)
    }
  end

  defp normalize_name(name) when is_atom(name) and not is_nil(name), do: Atom.to_string(name)
  defp normalize_name(name), do: name
end
