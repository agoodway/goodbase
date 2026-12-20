defmodule AcmeSettings.Plugin do
  @moduledoc false
  def manifest do
    %{
      "format" => 1,
      "id" => "acme.settings",
      "version" => "1.1.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "services" => ["settings.notify"],
      "handlers" => [
        %{
          "id" => "defaults",
          "kind" => "filter",
          "key" => "accounts.settings.defaults",
          "contract" => 1,
          "fields" => ["time_zone"]
        },
        %{
          "id" => "receipt",
          "kind" => "durable",
          "key" => "accounts.member.invited",
          "contract" => 1
        },
        %{
          "id" => "invited",
          "kind" => "live",
          "key" => "accounts.member.invited",
          "contract" => 1
        },
        %{
          "id" => "updated",
          "kind" => "live",
          "key" => "accounts.settings.updated",
          "contract" => 1
        }
      ],
      "schema" => nil
    }
  end

  def handle("defaults", _, _, _), do: {:ok, %{"time_zone" => "Europe/Paris"}}

  def handle(id, _, data, service) when id in ["updated", "invited", "receipt"],
    do: service.("settings.notify", data)
end
