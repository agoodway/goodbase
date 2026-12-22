defmodule GoodBase.Webhooks.Plugin do
  @moduledoc "Native webhook infrastructure. The host retains ownership of receiver declarations."
  alias GoodBase.Plugins.{ActivationCatalog, Store}
  alias GoodBase.Webhooks.{Inbound, Supervisor, Workers}

  @behaviour GoodBase.PgFlow.PluginGroup

  @doc "Only the original OTP application can run jobs without native admission."
  def handler(authorized, legacy), do: if(umbrella?(), do: legacy, else: authorized)

  defp umbrella?,
    do: match?({GoodBase.Webhooks.Application, _}, Application.spec(:goodbase_webhooks, :mod))

  @doc "The public receiver is available on producer nodes after installation sync."
  def available? do
    umbrella?() or installed?()
  end

  defp installed? do
    row = Store.installation("goodbase.webhooks")

    row.enabled and row.status == :active and row.mode == :installation and
      match?({:ok, _}, ActivationCatalog.lookup(row))
  end

  @doc "Installation manifest. Public migrations remain under GoodBase.Repo."
  def manifest do
    %{
      "format" => 1,
      "id" => "goodbase.webhooks",
      "version" => to_string(Application.spec(:goodbase_webhooks, :vsn)),
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  @doc "The package exposes no generic handler."
  def handle(_, _, _, _), do: {:error, :unavailable}

  @doc "Validates explicit host wiring before admitting the catalogs and dynamic consumers."
  def registrations do
    unless Application.spec(:goodbase_webhooks, :mod) in [nil, []] do
      raise ArgumentError, "webhooks already has an OTP application owner"
    end

    require_owner!(:extra_plugin_validators, Inbound.PluginExtension)
    require_owner!(:plugin_impact_providers, Inbound)

    unless GoodBaseWeb.WebhookReceiver.plug() == GoodBaseWeb.Webhooks.Inbound.Plug do
      raise ArgumentError, "missing webhook_receiver_plug owner"
    end

    [
      %{kind: :workload_source, key: "webhooks", capability: nil, options: %{module: Supervisor}},
      %{
        kind: :pgflow_group,
        key: "webhooks",
        capability: nil,
        options: %{module: __MODULE__, workload: :goodbase_webhooks}
      },
      %{
        kind: :runtime,
        key: "catalogs",
        capability: nil,
        options: %{scope: :node, supervisor: Supervisor}
      },
      %{
        kind: :runtime,
        key: "workers",
        capability: nil,
        options: %{
          scope: :node,
          supervisor: Workers,
          workload: :goodbase_webhooks,
          startup: :required
        }
      }
    ]
  end

  defp require_owner!(registry, expected) do
    owner = Application.get_env(:goodbase, registry, [])[:inbound_webhooks]

    unless owner == expected or owner == false do
      raise ArgumentError, "missing inbound_webhooks owner in #{registry}"
    end
  end

  @impl true
  def definitions do
    %{jobs: [], flows: [], dynamic: Enum.map(Supervisor.jobs(), &{&1, [scope: :installation]})}
  end
end
