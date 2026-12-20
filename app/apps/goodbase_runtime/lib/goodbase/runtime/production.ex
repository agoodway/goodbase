defmodule GoodBase.Runtime.Production do
  @moduledoc """
  The production application callback selects this profile independently of
  development. A disabled profile does not start any local or production services.
  """

  @doc "Returns the independently authorized production children."
  @spec children() :: [Supervisor.child_spec()]
  def children do
    case Application.get_env(:goodbase_runtime, __MODULE__, []) do
      opts when is_list(opts) ->
        if Keyword.keyword?(opts) and opts[:enabled] == true,
          do: [__MODULE__.Release.child_spec([])],
          else: []

      _ ->
        []
    end
  end
end
