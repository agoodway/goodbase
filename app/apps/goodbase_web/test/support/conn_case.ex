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

  alias GoodBase.Accounts.Scope
  alias GoodBase.AccountsFixtures

  using do
    quote do
      # The default endpoint for testing
      @endpoint GoodBaseWeb.Endpoint

      use GoodBaseWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import GoodBaseWeb.ConnCase
    end
  end

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Setup helper that registers and logs in users.

      setup :register_and_log_in_user

  It stores an updated connection and a registered user in the
  test context.
  """
  def register_and_log_in_user(context) do
    log_in_fixture(context, AccountsFixtures.user_fixture())
  end

  @doc """
  Setup helper that registers and logs in a superadmin.

      setup :register_and_log_in_superadmin

  It stores the same keys as `register_and_log_in_user/1`.
  """
  def register_and_log_in_superadmin(context) do
    log_in_fixture(context, AccountsFixtures.superadmin_fixture())
  end

  defp log_in_fixture(%{conn: conn} = context, user) do
    scope = Scope.for_user(user)

    opts =
      context
      |> Map.take([:token_authenticated_at])
      |> Enum.into([])

    %{conn: log_in_user(conn, user, opts), user: user, scope: scope}
  end

  @doc """
  Logs the given `user` into the `conn`.

  It returns an updated `conn`.
  """
  def log_in_user(conn, user, opts \\ []) do
    token = GoodBase.Accounts.generate_user_session_token(user)

    maybe_set_token_authenticated_at(token, opts[:token_authenticated_at])

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_token, token)
  end

  defp maybe_set_token_authenticated_at(_token, nil), do: nil

  defp maybe_set_token_authenticated_at(token, authenticated_at) do
    GoodBase.AccountsFixtures.override_token_authenticated_at(token, authenticated_at)
  end
end
