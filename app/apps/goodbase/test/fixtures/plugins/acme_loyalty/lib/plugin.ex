defmodule AcmeLoyalty.Plugin do
  @moduledoc false
  def manifest do
    %{
      "format" => 1,
      "id" => "acme.loyalty",
      "version" => "1.1.0",
      "host_api" => "~> 1.0",
      "requires" => [%{"id" => "acme.settings", "version" => "~> 1.0"}],
      "services" => ["loyalty.credit"],
      "handlers" => [
        %{
          "id" => "discount",
          "kind" => "filter",
          "key" => "commerce.cart.total",
          "contract" => 1,
          "fields" => ["total_cents"],
          "priority" => 50
        },
        %{
          "id" => "award",
          "kind" => "durable",
          "key" => "commerce.order.completed",
          "contract" => 1
        }
      ],
      "schema" => %{"prefix" => "acme_loyalty", "target" => 2}
    }
  end

  def handle("discount", _, %{"total_cents" => n}, _),
    do: {:ok, %{"total_cents" => div(n * 9, 10)}}

  def handle("award", _, %{"order_id" => id}, service),
    do: service.("loyalty.credit", %{"order_id" => id})
end
