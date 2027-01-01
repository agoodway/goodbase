defmodule GoodBaseWeb.ConnCase do
  @moduledoc """
  Test case for tests that need a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use GoodBaseWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  alias GoodBaseWeb.TestHelpers

  using do
    quote do
      # The default endpoint for testing
      @endpoint GoodBaseWeb.Endpoint

      use GoodBaseWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import GoodBaseWeb.ConnCase
      import GoodBase.Features.Testing, only: [run_unit: 2, run_unit: 3]
    end
  end

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  defdelegate register_and_log_in_user(context), to: TestHelpers
  defdelegate register_and_log_in_superadmin(context), to: TestHelpers
  defdelegate log_in_user(conn, user, opts \\ []), to: TestHelpers
end
