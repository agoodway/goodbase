defmodule GoodBase.Repo do
  @moduledoc """
  The PostgreSQL repository shared by every app in the umbrella.
  """
  use Ecto.Repo,
    otp_app: :goodbase,
    adapter: Ecto.Adapters.Postgres
end
