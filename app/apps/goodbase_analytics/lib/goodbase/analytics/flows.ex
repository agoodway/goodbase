defmodule GoodBase.Analytics.Flow do
  @moduledoc "Keeps GoodAnalytics queue definitions while authorizing every step attempt."

  @doc "Wraps a GoodAnalytics flow step in the installed plugin authorization check."
  defmacro __using__(opts) do
    step = Keyword.fetch!(opts, :step)
    flow = Keyword.fetch!(opts, :flow)

    quote do
      use GoodBase.PgFlow.PluginGroup, steps: [unquote(step)]
      @flow unquote(flow)
      @doc "Returns the original GoodAnalytics flow module."
      def source, do: @flow
      defdelegate __pgflow_slug__(), to: @flow
      defdelegate __pgflow_steps__(), to: @flow
      defdelegate __pgflow_cron_expression__(), to: @flow
      defdelegate __pgflow_cron_input__(), to: @flow
      @doc "Returns the queue definition with this adapter as the worker."
      def __pgflow_definition__, do: %{@flow.__pgflow_definition__() | module: __MODULE__}

      @doc "Resolves the authorized callback for this step."
      def __pgflow_handler__(unquote(step)),
        do: &(__MODULE__.unquote(:"execute_authorized_#{step}") / 2)

      defp execute(step, input, context), do: @flow.__pgflow_handler__(step).(input, context)
    end
  end
end

defmodule GoodBase.Analytics.Flows do
  @moduledoc "Installation-owned GoodAnalytics consumers."
  @behaviour GoodBase.PgFlow.PluginGroup
  alias GoodAnalytics.Flows

  defmodule CreatePartitions do
    @moduledoc false
    use GoodBase.Analytics.Flow, flow: Flows.CreatePartitions, step: :create_partitions
  end

  defmodule ConnectorPlanning do
    @moduledoc false
    use GoodBase.Analytics.Flow, flow: Flows.ConnectorPlanning, step: :plan
  end

  defmodule ConnectorDelivery do
    @moduledoc false
    use GoodBase.Analytics.Flow, flow: Flows.ConnectorDelivery, step: :deliver
  end

  defmodule ConnectorReconciliation do
    @moduledoc false
    use GoodBase.Analytics.Flow, flow: Flows.ConnectorReconciliation, step: :reconcile
  end

  @adapters [CreatePartitions, ConnectorPlanning, ConnectorDelivery, ConnectorReconciliation]

  @doc "The same ordered subset drives the umbrella and native workers."
  def configured do
    available = Map.new(@adapters, &{&1.source(), &1})

    selected =
      Application.get_env(:goodbase_analytics, :flows, Enum.map(@adapters, & &1.source()))

    unless is_list(selected) and selected == Enum.uniq(selected) and
             Enum.all?(selected, &Map.has_key?(available, &1)),
           do: raise(ArgumentError, "expected unique GoodAnalytics flow modules")

    Enum.map(selected, &Map.fetch!(available, &1))
  end

  @impl true
  def definitions do
    flows = for adapter <- configured(), do: {adapter, [scope: :installation]}
    %{flows: flows, jobs: [], dynamic: []}
  end
end
