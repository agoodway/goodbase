defmodule GoodBase.Support.FeatureFlagSource do
  @moduledoc """
  Declares the optional support bot responder feature flag in
  `GoodBase.FeatureFlags.Catalog` when `:bot_feature_flag` is configured on
  `:goodbase_support`.
  """

  @behaviour GoodBase.FeatureFlags.Source

  alias GoodBase.FeatureFlags.Definition

  @name_format ~r/\A[a-z][a-z0-9_]*\z/

  @impl true
  def key, do: "support"

  @impl true
  def name, do: "Support"

  @impl true
  def flags do
    case Application.get_env(:goodbase_support, :bot_feature_flag) do
      flag when (is_atom(flag) and flag not in [nil, true, false]) or is_binary(flag) ->
        flag_name = to_string(flag)

        if byte_size(flag_name) <= 60 and Regex.match?(@name_format, flag_name) do
          [
            %Definition{
              name: flag_name,
              description: "Enables the automated support bot responder for matching sessions.",
              owner: "support"
            }
          ]
        else
          []
        end

      _other ->
        []
    end
  end
end
