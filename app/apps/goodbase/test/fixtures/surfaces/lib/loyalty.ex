defmodule SurfaceFixture.Loyalty do
  @moduledoc false
  def manifest do
    %{
      "format" => 1,
      "id" => "acme.loyalty",
      "version" => "1.1.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "services" => [],
      "handlers" => [],
      "schema" => nil
    }
  end

  def handle("balance", _, _, _), do: {:ok, %{"points" => 10}}
  def handle("adjust", _, %{"points" => points}, _), do: {:ok, %{"points" => points}}

  def mcp_extensions do
    [read, write] = extensions().surfaces
    write = Map.merge(write, %{"channels" => ~w(page api mcp), "tool" => "loyalty_adjust"})
    %{surfaces: [read, write]}
  end

  def extensions do
    points = %{"points" => "integer"}

    read = %{
      "id" => "balance",
      "permission" => "view",
      "description" => "View points",
      "version" => 1,
      "kind" => "read",
      "channels" => ~w(page api mcp),
      "tool" => "loyalty_balance",
      "input" => %{},
      "output" => points,
      "page" => %{"key" => "points", "label" => "Points", "order" => 20, "actions" => ["adjust"]}
    }

    write = %{
      "id" => "adjust",
      "permission" => "adjust",
      "description" => "Adjust points",
      "version" => 1,
      "kind" => "write",
      "channels" => ~w(page api),
      "input" => points,
      "output" => points
    }

    %{
      surfaces: [read, write],
      workers: [%{"id" => "sync", "interval" => 60_000, "timeout" => 5000}]
    }
  end
end
