defmodule GoodBase.TimeZone do
  @moduledoc """
  IANA time zone names, validation, resolution, and formatting against the
  configured time zone database (`config :elixir, :time_zone_database`,
  `Tz.TimeZoneDatabase`).
  """

  @default "Etc/UTC"

  @iana_zones (case Tz.IanaDataDir.relevant_tzdata_dir_path() do
                 dir when is_binary(dir) ->
                   tab = Path.join(dir, "zone1970.tab")

                   if File.exists?(tab) do
                     tab
                     |> File.read!()
                     |> String.split("\n", trim: true)
                     |> Enum.reject(&String.starts_with?(&1, "#"))
                     |> Enum.map(fn line -> line |> String.split("\t") |> Enum.at(2) end)
                     |> Enum.filter(&is_binary/1)
                     |> Enum.sort()
                   else
                     []
                   end

                 _ ->
                   []
               end)
              |> then(&[@default | &1])
              |> Enum.uniq()

  @doc "The fallback IANA time zone (`\"Etc/UTC\"`)."
  @spec default() :: String.t()
  def default, do: @default

  @doc """
  Canonical IANA time zone names from the `tz` database, starting with
  `Etc/UTC` followed by every zone in `zone1970.tab` in alphabetical order.
  """
  @spec all() :: [String.t()]
  def all, do: @iana_zones

  @doc """
  True for a name of 1 to 255 characters that the database knows. Links
  (`US/Eastern`) and fixed zones (`Etc/GMT+5`, `UTC`) count.
  """
  @spec valid?(term()) :: boolean()
  def valid?(name) when is_binary(name) and byte_size(name) in 1..255,
    do: match?({:ok, _}, DateTime.now(name))

  def valid?(_name), do: false

  @doc """
  Validates a browser-reported time zone name (such as from LiveSocket
  connect params), mapping `"UTC"` to `"Etc/UTC"` and returning `nil` for
  anything unknown.
  """
  @spec normalize_browser(term()) :: String.t() | nil
  def normalize_browser("UTC"), do: @default

  def normalize_browser(zone) when is_binary(zone) do
    if valid?(zone), do: zone, else: nil
  end

  def normalize_browser(_other), do: nil

  @doc """
  Validates `field` on `changeset` as a known IANA time zone name. Leaves
  `nil` alone so callers can pair it with `validate_required/2` when needed.
  """
  @spec validate_time_zone(Ecto.Changeset.t(), atom()) :: Ecto.Changeset.t()
  def validate_time_zone(changeset, field \\ :time_zone) do
    Ecto.Changeset.validate_change(changeset, field, fn ^field, zone ->
      if valid?(zone), do: [], else: [{field, "is not a known time zone"}]
    end)
  end

  @doc """
  Resolves the effective IANA time zone for a scope, user, or account:
  the user's preference when set, otherwise the account's default, otherwise
  `Etc/UTC`.
  """
  @spec effective(map() | nil) :: String.t()
  def effective(%{user: user, account: account}), do: effective(user, account)
  def effective(%{time_zone: tz}) when is_binary(tz) and tz != "", do: tz
  def effective(_other), do: @default

  @doc """
  Resolves the effective IANA time zone for a user and account pair: the
  user's preference when set, otherwise the account's default, otherwise
  `Etc/UTC`.
  """
  @spec effective(map() | nil, map() | nil) :: String.t()
  def effective(%{time_zone: tz}, _account) when is_binary(tz) and tz != "", do: tz
  def effective(_user, %{time_zone: tz}) when is_binary(tz) and tz != "", do: tz
  def effective(_user, _account), do: @default

  @doc """
  Returns `{zone, source}` for a scope, where `source` is `:user`, `:account`,
  or `:default`.
  """
  @spec effective_source(map() | nil) :: {String.t(), :user | :account | :default}
  def effective_source(%{user: %{time_zone: tz}}) when is_binary(tz) and tz != "",
    do: {tz, :user}

  def effective_source(%{account: %{time_zone: tz}}) when is_binary(tz) and tz != "",
    do: {tz, :account}

  def effective_source(_other), do: {@default, :default}

  @doc """
  Formats the UTC offset of `zone` at `now` as `UTC+HH:MM` or `UTC-HH:MM`.
  """
  @spec offset_label(String.t(), DateTime.t()) :: String.t()
  def offset_label(zone, now \\ DateTime.utc_now()) when is_binary(zone) do
    case DateTime.shift_zone(now, zone) do
      {:ok, %DateTime{utc_offset: utc_offset, std_offset: std_offset}} ->
        total_minutes = div(utc_offset + std_offset, 60)
        sign = if total_minutes >= 0, do: "+", else: "-"
        abs_minutes = abs(total_minutes)
        hours = div(abs_minutes, 60)
        minutes = rem(abs_minutes, 60)
        "UTC#{sign}#{pad2(hours)}:#{pad2(minutes)}"

      {:error, _} ->
        "UTC+00:00"
    end
  end

  @doc """
  Formats a time zone name with its current UTC offset, such as
  `"America/New_York (UTC-05:00)"`.
  """
  @spec label(String.t(), DateTime.t()) :: String.t()
  def label(zone, now \\ DateTime.utc_now()) when is_binary(zone) do
    "#{zone} (#{offset_label(zone, now)})"
  end

  @doc """
  Picker `{label, value}` options for every canonical IANA zone, with any
  valid zones in `extra` (such as a browser zone or stored link zone)
  prepended so they stay selectable.
  """
  @spec options([term()], DateTime.t()) :: [{String.t(), String.t()}]
  def options(extra \\ [], now \\ DateTime.utc_now()) do
    extra
    |> Enum.filter(&valid?/1)
    |> Kernel.++(@iana_zones)
    |> Enum.uniq()
    |> Enum.map(&{label(&1, now), &1})
  end

  @doc """
  Shifts a `DateTime` or UTC `NaiveDateTime` into `zone_or_scope` (an IANA
  name, scope, user, or account). Falls back to `Etc/UTC` if the zone is
  unknown.
  """
  @spec shift(DateTime.t() | NaiveDateTime.t(), String.t() | map() | nil) :: DateTime.t()
  def shift(%NaiveDateTime{} = naive, zone_or_scope) do
    naive |> DateTime.from_naive!(@default) |> shift(zone_or_scope)
  end

  def shift(%DateTime{} = datetime, zone) when is_binary(zone) do
    case DateTime.shift_zone(datetime, zone) do
      {:ok, shifted} -> shifted
      {:error, _} -> DateTime.shift_zone!(datetime, @default)
    end
  end

  def shift(%DateTime{} = datetime, scope_or_record) do
    shift(datetime, effective(scope_or_record))
  end

  @doc """
  The instant of local `date` and `time` in `zone`. A time in a
  spring-forward gap moves to the first instant after the gap; an ambiguous
  time in a fall-back overlap takes the earlier instant.
  """
  @spec local_instant(Date.t(), Time.t(), String.t()) :: {:ok, DateTime.t()} | {:error, term()}
  def local_instant(%Date{} = date, %Time{} = time, zone) do
    case DateTime.new(date, time, zone) do
      {:ok, instant} -> {:ok, instant}
      {:ambiguous, first, _later} -> {:ok, first}
      {:gap, _before, after_gap} -> {:ok, after_gap}
      {:error, reason} -> {:error, reason}
    end
  end

  defp pad2(n) when n < 10, do: "0#{n}"
  defp pad2(n), do: Integer.to_string(n)
end
