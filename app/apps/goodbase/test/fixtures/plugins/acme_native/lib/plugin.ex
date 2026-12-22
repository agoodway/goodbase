defmodule AcmeNative.Plugin do
  @moduledoc false
  def manifest do
    %{
      "format" => 1,
      "id" => "acme.native",
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => Process.get(:native_services, []),
      "schema" => nil
    }
  end

  def handle(_, _, _, _), do: {:error, :unavailable}

  def namespaces, do: Process.get(:native_vault_namespaces, [[id: "acme.native.tokens"]])

  def registrations do
    send(self(), :registrations)
    Process.get(__MODULE__, [])
  end

  def examples do
    [
      {:permission_feature, nil, %{module: __MODULE__}},
      {:mcp_component, "read", %{module: __MODULE__}},
      {:browser_router, "read", %{module: __MODULE__, prefix: "/dashboard/native"}},
      {:post_session_plug, "read", %{module: __MODULE__, prefix: "/dashboard/native"}},
      {:navigation, "read", %{permission: "native:read", path: "/dashboard/native"}},
      {:assets, nil, %{js: ["assets/index.js"], css: ["assets/app.css"]}},
      {:api_router, "read", %{module: __MODULE__, prefix: "/api/v1/native"}},
      {:channel, "read", %{module: __MODULE__, namespace: "native"}},
      {:settings, nil, %{version: 1, fields: %{"active" => %{"type" => "boolean"}}}},
      {:secret_slots, nil, %{slots: %{"token" => ["read"]}}},
      {:services, nil, %{ids: ["native.notify"]}},
      {:runtime, nil, %{supervisor: __MODULE__, scope: :node}},
      {:workload, nil, %{id: :imports, consumer: __MODULE__}},
      {:vault_namespace, nil, %{module: __MODULE__}}
    ]
    |> Map.new(fn {kind, cap, opts} ->
      {kind,
       %{
         kind: kind,
         key: "native",
         capability: cap,
         owns: kind == :browser_router,
         revision: 1,
         options: opts
       }}
    end)
  end

  def vectors do
    for mode <- [:account, :installation],
        binding <- [true, false],
        permission <- [true, false] do
      %{
        mode: mode,
        binding: binding,
        permission: permission,
        allowed: permission and (mode == :installation or binding)
      }
    end
  end
end

defmodule AcmeNative.Second do
  @moduledoc false
  def manifest, do: Map.put(AcmeNative.Plugin.manifest(), "id", "acme.second")
  defdelegate handle(id, ctx, data, service), to: AcmeNative.Plugin
  def registrations, do: Process.get(__MODULE__, [])
end
