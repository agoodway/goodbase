defmodule GoodBase.Settings.Sources.Brand do
  @moduledoc "The product's name and mark, which `GoodBaseWeb.Brand` reads."
  @behaviour GoodBase.Settings.Source

  alias GoodBase.Settings.Setting

  @impl true
  def key, do: "brand"

  @impl true
  def name, do: "Brand"

  @impl true
  def description, do: "Product name and mark displayed across pages, navigation and API docs."

  @impl true
  def settings do
    [
      %Setting{
        key: "brand:name",
        label: "Product name",
        description: "Shown in page titles, the top bar, the admin nav and the API reference.",
        type: :string,
        default: "GoodBase",
        config: [:goodbase_web, :brand, :name],
        max_length: 60
      },
      %Setting{
        key: "brand:mark",
        label: "Mark",
        description: "The letters drawn in a square where there is no logo image.",
        type: :string,
        default: "GB",
        config: [:goodbase_web, :brand, :mark],
        max_length: 3
      }
    ]
  end
end
