defmodule GoodBase.SupportWeb.Helpers do
  @moduledoc """
  Shared display and filter helpers for `GoodBase.SupportWeb` LiveViews.
  """

  @doc "Formats a UTC `DateTime` as `YYYY-MM-DD HH:MM UTC` per `DESIGN.md`."
  @spec format_timestamp(DateTime.t() | NaiveDateTime.t() | nil) :: String.t()
  def format_timestamp(nil), do: "-"

  def format_timestamp(%DateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")
  end

  def format_timestamp(%NaiveDateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")
  end

  @doc "Maps a ticket or session status atom to a `status_badge/1` kind."
  @spec status_badge_kind(atom()) :: String.t()
  def status_badge_kind(:open), do: "primary"
  def status_badge_kind(:in_progress), do: "primary"
  def status_badge_kind(:waiting_on_support), do: "error"
  def status_badge_kind(:waiting_on_customer), do: "neutral"
  def status_badge_kind(:resolved), do: "neutral"
  def status_badge_kind(:closed), do: "neutral"
  def status_badge_kind(_), do: "neutral"

  @doc "Maps a ticket priority atom to a `status_badge/1` kind."
  @spec priority_badge_kind(atom()) :: String.t()
  def priority_badge_kind(:urgent), do: "error"
  def priority_badge_kind(:high), do: "primary"
  def priority_badge_kind(_), do: "neutral"

  @doc "Turns an enum atom into a sentence-case display label."
  @spec humanize_enum(atom() | String.t() | nil) :: String.t()
  def humanize_enum(nil), do: "-"

  def humanize_enum(val) do
    val
    |> to_string()
    |> String.replace("_", " ")
    |> String.capitalize()
  end

  @doc "Keeps only string-valued params for `LiveFilter.from_params/2`."
  @spec string_params(map()) :: map()
  def string_params(params) when is_map(params) do
    Map.filter(params, fn {_key, value} -> is_binary(value) end)
  end

  @doc "Keeps only filters whose operator is offered by their `LiveFilter` config."
  @spec offered_filters([LiveFilter.Filter.t()]) :: [LiveFilter.Filter.t()]
  def offered_filters(filters) do
    Enum.flat_map(filters, fn filter ->
      cond do
        filter.operator in filter.config.operators -> [filter]
        filter.config.always_on -> [LiveFilter.Filter.new(filter.config)]
        true -> []
      end
    end)
  end
end
