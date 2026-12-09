defmodule GoodBase.Routines.Jido do
  @moduledoc "The Jido instance that supervises agents started by the routines agent tools."
  use Jido, otp_app: :goodbase_routines
end
