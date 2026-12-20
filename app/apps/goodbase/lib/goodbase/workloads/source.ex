defmodule GoodBase.Workloads.Source do
  @moduledoc """
  Declares an app's exact workload keys before its supervision tree starts.
  Register the source under its OTP app in the umbrella configuration:

      config :goodbase, :extra_workloads, media: Media.Workloads

  `workloads/0` may read configuration (for example, configured pool names),
  but must not depend on running processes or register any providers.
  """

  alias GoodBase.Hooks.Schema

  @type key :: atom() | {atom(), atom()}

  @doc "Returns the app atom and/or named keys owned by this app."
  @callback workloads() :: [key()]

  @doc "Checks the callback without reading runtime configuration during registration."
  @spec validate!(GoodBase.Plugins.Registration.t()) :: :ok
  def validate!(%{kind: :workload_source, options: %{module: source}}),
    do: GoodBase.DomainExtensions.validate!([source], __MODULE__)

  @doc "Resolves one source and enforces exact ownership for both distribution modes."
  @spec declarations!(atom(), module()) :: [key()]
  def declarations!(app, source) do
    GoodBase.DomainExtensions.validate!([source], __MODULE__)

    keys = source.workloads()

    unless Schema.proper_list?(keys),
      do: raise(ArgumentError, "#{inspect(source)}.workloads/0 must return a list")

    Enum.each(keys, fn
      ^app ->
        :ok

      {^app, name} when is_atom(name) and name not in [nil, false, true, :undefined] ->
        if Regex.match?(~r/[,\s:]|^$/, Atom.to_string(name)),
          do: raise(ArgumentError, "invalid workload name")

      key ->
        raise ArgumentError, "invalid workload #{inspect(key)} for #{inspect(app)}"
    end)

    keys
  end
end
