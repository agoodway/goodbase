defmodule GoodBase.Support.VisitorContext do
  @moduledoc """
  Optional behaviour for enriching support sessions with visitor journey context
  (such as landing page, referrer, UTM parameters, and device info) and tracking
  support milestones.

  Configure an adapter with:

      config :goodbase_support, :visitor_context, GoodBase.Support.VisitorContext.GoodAnalytics
  """

  alias GoodBase.Accounts.{Account, User}

  @type input :: %{
          cookies: map(),
          user: User.t() | nil,
          account: Account.t() | nil
        }

  @type result ::
          {:ok, %{optional(:ga_visitor_id) => Ecto.UUID.t(), context: map()}}
          | :skip

  @doc "Fetches visitor context for a newly started or refreshed support session."
  @callback fetch(input()) :: result()

  @doc "Optionally records a support milestone event."
  @callback track(event_name :: String.t(), metadata :: map(), context :: map()) :: :ok

  @optional_callbacks track: 3

  @doc "Invokes the configured `visitor_context` adapter safely, returning `:skip` if unset or failing."
  @spec fetch(input()) :: result()
  def fetch(input) when is_map(input) do
    case adapter() do
      nil ->
        :skip

      module ->
        try do
          module.fetch(input)
        rescue
          _ -> :skip
        end
    end
  end

  @doc "Invokes the configured `visitor_context` adapter's `track/3` callback safely."
  @spec track(String.t(), map(), map()) :: :ok
  def track(event_name, metadata, context) do
    case adapter() do
      nil ->
        :ok

      module ->
        if function_exported?(module, :track, 3) do
          try do
            module.track(event_name, metadata, context)
          rescue
            _ -> :ok
          end
        end

        :ok
    end
  end

  defp adapter do
    case Application.get_env(:goodbase_support, :visitor_context) do
      module when is_atom(module) and not is_nil(module) and not is_boolean(module) ->
        if Code.ensure_loaded?(module) and function_exported?(module, :fetch, 1),
          do: module,
          else: nil

      _ ->
        nil
    end
  end
end
