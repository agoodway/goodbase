defmodule GoodBase.Notifications.DigestSchedule do
  @moduledoc """
  When a user's digest email is sent in one account: on `cadence` days
  (`:daily`, `:weekdays` or `:weekly` on ISO `weekday`) at the local
  quarter-hour `send_time` in `time_zone`. `next_send_at` is the next due
  time in UTC (`GoodBase.Notifications.Schedule.next_after/2`).

  `sending_until` is the send lease and `completed_occurrence_at` the last
  occurrence handled, so an occurrence is sent at most once.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.TimeZone

  @type t :: %__MODULE__{}

  @fields [:cadence, :weekday, :send_time, :time_zone, :enabled]
  @hh_mm ~r/\A([01]\d|2[0-3]):[0-5]\d\z/

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "notification_digest_schedules" do
    field :cadence, Ecto.Enum, values: [:daily, :weekdays, :weekly]
    field :weekday, :integer, default: 1
    field :send_time, :time
    field :time_zone, :string
    field :enabled, :boolean, default: true
    field :next_send_at, :utc_datetime_usec
    field :sending_until, :utc_datetime_usec
    field :completed_occurrence_at, :utc_datetime_usec

    belongs_to :account, Account
    belongs_to :user, User

    timestamps()
  end

  @doc """
  Validates the user-editable fields. A `send_time` string is `HH:MM` on a
  quarter hour. Messages never echo the submitted value.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(schedule, attrs) do
    schedule
    |> cast(normalize_send_time(attrs), @fields, empty_values: [])
    |> validate_required(@fields)
    |> validate_number(:weekday, greater_than_or_equal_to: 1, less_than_or_equal_to: 7)
    |> validate_change(:send_time, fn :send_time, time ->
      if rem(time.minute, 15) == 0 and time.second == 0 and elem(time.microsecond, 0) == 0,
        do: [],
        else: [send_time: "must be on a quarter hour (HH:00, HH:15, HH:30 or HH:45)"]
    end)
    |> validate_change(:time_zone, fn :time_zone, zone ->
      if TimeZone.valid?(zone), do: [], else: [time_zone: "is not a known time zone"]
    end)
  end

  defp normalize_send_time(attrs) when is_map(attrs) do
    Enum.into(attrs, %{}, fn
      {key, value} when key in [:send_time, "send_time"] and is_binary(value) ->
        {key, if(Regex.match?(@hh_mm, value), do: value <> ":00", else: :invalid)}

      pair ->
        pair
    end)
  end
end
