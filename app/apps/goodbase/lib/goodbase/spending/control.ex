defmodule GoodBase.Spending.Control do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:target, :string, autogenerate: false}
  schema "spending_controls" do
    field :limits, :map
    field :window, :string, source: :limit_window, default: "daily"
    field :window_generation, :integer, default: 0
    field :paused, :boolean, default: false
    field :revision, :integer, default: 0
  end
end
