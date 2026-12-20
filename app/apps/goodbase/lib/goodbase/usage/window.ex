defmodule GoodBase.Usage.Window do
  @moduledoc "Counters for one account, meter and UTC period."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "usage_windows" do
    field :account_id, :binary_id
    field :key, :string
    field :period, :utc_datetime_usec
    field :current, :integer, default: 0
    field :reserved, :integer, default: 0
  end

  @doc "Inclusive start and exclusive reset for a UTC calendar period."
  def bounds(%{meter: :consumption, period: period}, at), do: bounds(period, at)
  def bounds(%{meter: meter}, at) when meter in [:resource, :concurrent], do: bounds(:none, at)
  def bounds(:none, _), do: {~U[1970-01-01 00:00:00.000000Z], nil}

  def bounds(period, at) do
    date = at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_date()

    {first, last} =
      case period do
        :month -> {Date.beginning_of_month(date), Date.end_of_month(date)}
        :day -> {date, date}
      end

    {DateTime.new!(first, ~T[00:00:00.000000]),
     DateTime.new!(Date.add(last, 1), ~T[00:00:00.000000])}
  end
end
