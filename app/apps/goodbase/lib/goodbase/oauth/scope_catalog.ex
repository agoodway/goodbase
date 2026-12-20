defmodule GoodBase.Oauth.ScopeDef do
  @moduledoc "OAuth and API key grant definition."
  @enforce_keys [:name, :label, :targets]
  defstruct [:name, :label, :targets, :description]
end

defmodule GoodBase.Oauth.ScopeCatalog do
  @moduledoc """
  Scope names for each grant target, including product scopes.

  The targets are `:api` and `:mcp` for OAuth tokens, `:service_credential` for
  service account credentials and `:admin_api_key` for admin API keys.
  """
  alias GoodBase.Extensions
  alias GoodBase.Oauth
  @targets [:api, :mcp, :service_credential, :admin_api_key]
  @builtins (for {channel, targets} <- [
                   {:api, [:api, :service_credential, :admin_api_key]},
                   {:mcp, [:mcp, :service_credential]}
                 ],
                 action <- ["read", "write"] do
               %{
                 name: "#{channel}:#{action}",
                 label: "#{String.upcase(to_string(channel))} #{action}",
                 targets: targets
               }
             end)

  @doc "Built-in and registered scope definitions."
  @spec list() :: [map()]
  def list,
    do:
      @builtins ++
        Extensions.entries(:extra_oauth_scopes) ++
        Enum.reject(
          Keyword.get(Application.get_env(:goodbase, Oauth, []), :scopes, []),
          &is_binary/1
        )

  @doc "Names granted to a particular target."
  @spec names(atom()) :: [String.t()]
  def names(target), do: for(scope <- list(), target in scope.targets, do: scope.name)

  @doc "Adds product scope choices to a key form, preserving its built-in labels and hints."
  @spec key_options(atom(), [tuple()]) :: [tuple()]
  def key_options(target, builtins) do
    custom =
      for scope <- list(),
          target in scope.targets,
          not List.keymember?(builtins, scope.name, 0) do
        {scope.name, scope.label, Map.get(scope, :description) || scope.name}
      end

    builtins ++ custom
  end

  @doc "Maps scope names to their display labels."
  @spec labels() :: map()
  def labels, do: Map.new(list(), &{&1.name, &1.label})

  @doc "Checks names, labels and allowed targets before startup."
  @spec validate!() :: :ok
  def validate! do
    for scope <- list() do
      unless valid?(scope), do: raise(ArgumentError, "invalid OAuth scope definition")
    end

    Extensions.unique!(Enum.map(list(), & &1.name), :oauth_scope)
  end

  defp valid?(%{name: name, label: label, targets: [_ | _] = targets}) do
    is_binary(name) and Regex.match?(~r/\A[\x21\x23-\x5b\x5d-\x7e]+\z/, name) and
      is_binary(label) and label != "" and Enum.all?(targets, &(&1 in @targets))
  end

  defp valid?(_), do: false
end
