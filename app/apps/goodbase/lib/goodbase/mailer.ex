defmodule GoodBase.Mailer do
  @moduledoc """
  Delivers email through the Swoosh adapter configured for `:goodbase`.
  """
  use Swoosh.Mailer, otp_app: :goodbase
end
