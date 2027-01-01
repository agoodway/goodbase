defmodule GoodBase.Observability.Plugin do
  @moduledoc "Installation-wide metrics with independently selectable retention."
  @behaviour GoodBase.Workloads.Source

  @impl true
  def workloads, do: [goodbase_observability: :retention]

  @doc "Observability owns no application Repo migrations."
  @spec manifest() :: map()
  def manifest do
    %{
      "format" => 1,
      "id" => "goodbase.observability",
      "version" => to_string(Application.spec(:goodbase_observability, :vsn)),
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  @doc false
  def handle(_, _, _, _), do: {:error, :unavailable}

  @doc "The host starts the runtime after installation admission."
  @spec registrations() :: [map()]
  def registrations do
    [
      %{
        kind: :workload_source,
        key: "retention",
        capability: nil,
        options: %{module: __MODULE__}
      },
      %{
        kind: :runtime,
        key: "metrics",
        capability: nil,
        options: %{scope: :node, startup: :async, supervisor: GoodBase.Observability}
      }
    ]
  end
end
