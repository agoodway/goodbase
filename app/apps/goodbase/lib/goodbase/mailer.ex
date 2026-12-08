defmodule GoodBase.Mailer do
  @moduledoc """
  Delivers email through the Swoosh adapter configured for `:goodbase`.
  """
  use Swoosh.Mailer, otp_app: :goodbase

  @doc """
  The configured sender, as `{name, address}`.
  """
  def default_from do
    config = Application.fetch_env!(:goodbase, __MODULE__)
    {config[:from_name], config[:from_address]}
  end
end
