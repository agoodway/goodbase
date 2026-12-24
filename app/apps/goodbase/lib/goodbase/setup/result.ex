defmodule GoodBase.Setup.Result do
  @moduledoc "The latest saved status of one setup step, written by `GoodBase.Setup.refresh/0`."
  use Ecto.Schema

  @primary_key false
  schema "setup_check_results" do
    field :provider, :string
    field :step_id, :string
    field :label, :string
    field :position, :integer
    field :status, Ecto.Enum, values: [:done, :todo, :blocked, :error, :unknown]
    field :detail, :string
    field :required, :boolean
    field :checked_at, :utc_datetime_usec
  end
end
