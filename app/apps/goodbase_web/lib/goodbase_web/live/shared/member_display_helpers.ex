defmodule GoodBaseWeb.Shared.MemberDisplayHelpers do
  @moduledoc """
  Error messages and date formatting shared by the member management pages.
  """

  @doc """
  The flash message for a failed member action.

      iex> GoodBaseWeb.Shared.MemberDisplayHelpers.error_message(:unauthorized)
      "You are not authorized to do that."
  """
  @spec error_message(term()) ::
          String.t()
  def error_message(:unauthorized), do: "You are not authorized to do that."
  def error_message(:not_found), do: "User not found."
  def error_message(:self), do: "You cannot remove yourself."
  def error_message(:last_owner), do: "An account must keep at least one owner."
  def error_message(:locked_member), do: "Unlock this user before making them an owner."
  def error_message(_reason), do: "The member action could not be completed."

  @doc """
  Formats a date or time as `YYYY-MM-DD`.

      iex> GoodBaseWeb.Shared.MemberDisplayHelpers.format_date(~U[2026-12-07 10:00:00Z])
      "2026-12-07"
  """
  @spec format_date(NaiveDateTime.t() | DateTime.t() | Date.t()) :: String.t()
  def format_date(%module{} = date) when module in [NaiveDateTime, DateTime, Date],
    do: Calendar.strftime(date, "%Y-%m-%d")
end
