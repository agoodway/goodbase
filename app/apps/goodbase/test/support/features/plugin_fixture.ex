defmodule GoodBase.Features.PluginFixture do
  @moduledoc """
  A stand-in plugin for tests, `acme.units` in the app `:acme_units`, that
  registers one feature source with the unit `acme.units.send`.
  `with_plugin/1` runs a function with it installed as the candidate.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias GoodBase.{Hooks, Plugins}

  defmodule Plugin do
    @moduledoc false
    def manifest do
      %{
        "format" => 1,
        "id" => "acme.units",
        "version" => "1.0.0",
        "host_api" => "~> 1.0",
        "requires" => [],
        "handlers" => [],
        "services" => [],
        "schema" => nil
      }
    end

    def handle(_, _, _, _), do: {:error, :unavailable}

    def registrations,
      do: [
        %{
          kind: :feature_source,
          key: "units",
          capability: nil,
          options: %{module: __MODULE__.Source}
        }
      ]

    defmodule Source do
      @moduledoc false
      @behaviour GoodBase.Features.Source
      @impl true
      def feature do
        %{
          id: "acme.units",
          units: [
            %{
              id: "acme.units.send",
              name: "Send an invoice",
              operations: ["acme.units.send"],
              outcomes: %{success: "the customer has it", rejected: "nothing is sent"}
            }
          ]
        }
      end
    end
  end

  @doc "Runs `fun` with the plugin installed, from a test process."
  @spec with_plugin((-> result)) :: result when result: term()
  def with_plugin(fun) do
    :ok =
      :application.load(
        {:application, :acme_units, [vsn: ~c"1.0.0", modules: [Plugin, Plugin.Source]]}
      )

    on_exit(fn -> Application.unload(:acme_units) end)

    record = %{
      id: "acme.units",
      app: :acme_units,
      entry: Plugin,
      activation: :installation,
      grants: [],
      allowed_kinds: [:feature_source]
    }

    Plugins.with_candidate(Plugins.Catalog.build!([record], %Hooks.Catalog{}), fun)
  end
end
