defmodule Rehearsal.Plugin do
  def manifest do
    %{
      "format" => 1,
      "id" => "demo.rotation",
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  def handle(_, _, _, _), do: {:error, :unavailable}

  def registrations do
    [
      %{
        kind: :channel,
        key: "records",
        capability: "read",
        owns: true,
        options: %{module: __MODULE__, namespace: "rotation"}
      }
    ]
  end

  def join(_, _, socket), do: {:ok, socket}
  def permission, do: "plugins:view"
  def outbound_events, do: ["updated"]
end

:ok = :application.load({:application, :rotation, [vsn: ~c"1.0.0", modules: [Rehearsal.Plugin]]})

Application.put_env(:goodbase, :extra_plugins,
  rotation: %{
    id: "demo.rotation",
    app: :rotation,
    entry: Rehearsal.Plugin,
    activation: :installation,
    grants: [],
    allowed_kinds: [:channel]
  }
)
