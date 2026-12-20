defmodule GoodBase.Webhooks.Schedule do
  @moduledoc """
  When to try a delivery again: 5 s, 5 min, 30 min, 2 h, 5 h, 10 h and 10 h
  after attempts 1 to 7 (about 28 hours), then give up after attempt 8.
  Each step gets ±10% jitter.

  A `Retry-After` header (seconds or an HTTP date) replaces the step when it
  asks for longer, capped at 10 hours.
  """

  @delays [5, 300, 1_800, 7_200, 18_000, 36_000, 36_000]
  @max_attempts length(@delays) + 1
  @cap 36_000

  @doc "Scheduled attempts a delivery gets before it fails (8)."
  @spec max_attempts() :: pos_integer()
  def max_attempts, do: @max_attempts

  @doc """
  The wait in seconds after the `attempt_count`th attempt failed, or
  `:give_up` when it was the last.
  """
  @spec next_delay(pos_integer(), String.t() | nil, DateTime.t()) ::
          {:retry, pos_integer()} | :give_up
  def next_delay(attempt_count, retry_after, now \\ DateTime.utc_now())

  def next_delay(attempt_count, _retry_after, _now) when attempt_count >= @max_attempts,
    do: :give_up

  def next_delay(attempt_count, retry_after, now) when attempt_count >= 1 do
    step = jitter(Enum.at(@delays, attempt_count - 1))

    case parse_retry_after(retry_after, now) do
      seconds when is_integer(seconds) and seconds > step -> {:retry, min(seconds, @cap)}
      _other -> {:retry, step}
    end
  end

  defp jitter(seconds) do
    spread = max(div(seconds, 10), 1)
    max(seconds - spread + :rand.uniform(2 * spread + 1) - 1, 1)
  end

  defp parse_retry_after(nil, _now), do: nil

  defp parse_retry_after(value, now) do
    value = String.trim(value)

    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 -> seconds
      _other -> parse_http_date(value, now)
    end
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # IMF-fixdate, e.g. "Wed, 21 Oct 2015 07:28:00 GMT".
  defp parse_http_date(value, now) do
    with [_, day, month, year, time] <-
           Regex.run(~r/\A\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d{2}:\d{2}:\d{2}) GMT\z/, value),
         index when is_integer(index) <- Enum.find_index(@months, &(&1 == month)),
         {:ok, date} <-
           Date.new(String.to_integer(year), index + 1, String.to_integer(day)),
         {:ok, time} <- Time.from_iso8601(time),
         {:ok, at} <- DateTime.new(date, time) do
      DateTime.diff(at, now)
    else
      _ -> nil
    end
  end
end
