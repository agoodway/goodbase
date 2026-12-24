defmodule GoodBase.Mailer do
  @moduledoc """
  Delivers email through the Swoosh adapter configured for `:goodbase`.
  """
  use Swoosh.Mailer, otp_app: :goodbase

  @doc """
  Whether email leaves the server. False under `MAILER_ADAPTER=disabled`, which
  discards each email but still reports it as delivered.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    Application.fetch_env!(:goodbase, __MODULE__)[:adapter] != Swoosh.Adapters.Logger
  end

  @doc """
  The configured sender, as `{name, address}`.
  """
  def default_from do
    config = Application.fetch_env!(:goodbase, __MODULE__)
    {config[:from_name], config[:from_address]}
  end
end
