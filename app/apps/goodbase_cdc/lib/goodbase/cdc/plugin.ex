defmodule GoodBase.CDC.Plugin do
  @moduledoc "Installation-wide CDC runtime selected by the bare goodbase_cdc workload."
  @behaviour GoodBase.PgFlow.PluginGroup
  alias GoodBase.CDC
  alias GoodBase.CDC.Triggers.ActionJob

  @doc "CDC retains its existing public Repo migrations."
  @spec manifest() :: map()
  def manifest do
    %{
      "format" => 1,
      "id" => "goodbase.cdc",
      "version" => to_string(Application.spec(:goodbase_cdc, :vsn)),
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  @doc "CDC has no generic handlers."
  def handle(_, _, _, _), do: {:error, :unavailable}

  @impl true
  def definitions do
    %{jobs: [{ActionJob, [scope: :installation]}], flows: [], dynamic: []}
  end

  @doc "The host selects the node before starting the shared supervisor."
  @spec registrations() :: [map()]
  def registrations do
    [
      %{kind: :workload_source, key: "cdc", capability: nil, options: %{module: CDC.Application}},
      %{
        kind: :pgflow_group,
        key: "cdc_action",
        capability: nil,
        options: %{module: __MODULE__, workload: {:goodbase, :pgflow}}
      },
      %{
        kind: :runtime,
        key: "capture",
        capability: nil,
        options: %{
          scope: :node,
          startup: :required,
          workload: :goodbase_cdc,
          supervisor: __MODULE__
        }
      }
    ]
  end

  @doc false
  def child_spec(_context), do: CDC.Supervisor.child_spec(true)
end
