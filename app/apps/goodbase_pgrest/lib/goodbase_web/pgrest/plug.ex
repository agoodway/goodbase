defmodule GoodBase.PgRestWeb.Plug do
  @moduledoc """
  Pre-parser endpoint plug that serves the configured PgRest mount path
  (default `"/rest/v1"`).

  Register it in `config/user_app.exs` when enabling `:goodbase_pgrest`:

      config :goodbase_pgrest,
        enabled: true,
        otp_app: :my_app

      config :goodbase_web, :pre_parser_plugs,
        pgrest: {GoodBase.PgRestWeb.Plug, []}

  Runs before `Plug.Parsers` and `Plug.Session` so `PgRest.Plug` reads raw
  request bodies directly. When `:goodbase_pgrest` is disabled or the request
  path does not match the mount prefix, returns `conn` untouched.
  """

  @behaviour Plug

  import Plug.Conn, only: [halt: 1]

  alias GoodBase.PgRest.Config
  alias GoodBase.PgRestWeb.AuthPlug
  alias GoodBaseWeb.Plugs.RateLimit

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case Config.runtime() do
      %{prefix: prefix} = runtime ->
        if List.starts_with?(conn.path_info, prefix) do
          serve(conn, runtime)
        else
          conn
        end

      nil ->
        conn
    end
  end

  defp serve(conn, runtime) do
    {_matched, rest} = Enum.split(conn.path_info, length(runtime.prefix))

    conn = %{
      conn
      | script_name: conn.script_name ++ runtime.prefix,
        path_info: rest
    }

    conn
    |> run_cors(runtime.cors_opts)
    |> run_if_not_halted(&run_auth(&1, runtime.auth))
    |> run_if_not_halted(&run_rate_limit(&1, runtime.rate_limit_opts))
    |> run_if_not_halted(&run_pgrest(&1, runtime.pgrest_opts))
  end

  defp run_cors(conn, cors_opts), do: CORSPlug.call(conn, cors_opts)

  defp run_auth(conn, :api_key), do: AuthPlug.call(conn, [])
  defp run_auth(conn, :rls), do: conn
  defp run_auth(conn, {mod, initialized_opts}), do: mod.call(conn, initialized_opts)

  defp run_rate_limit(conn, nil), do: conn
  defp run_rate_limit(conn, rate_limit_opts), do: RateLimit.call(conn, rate_limit_opts)

  defp run_pgrest(conn, pgrest_opts) do
    with_account_logger_metadata(conn, fn ->
      conn
      |> PgRest.Plug.call(pgrest_opts)
      |> halt()
    end)
  end

  defp with_account_logger_metadata(conn, fun) do
    case conn.assigns[:current_account] do
      %{id: account_id} ->
        previous = Keyword.get(Logger.metadata(), :pgrest_account_id)
        Logger.metadata(pgrest_account_id: account_id)

        try do
          fun.()
        after
          Logger.metadata(pgrest_account_id: previous)
        end

      _no_account ->
        fun.()
    end
  end

  defp run_if_not_halted(%Plug.Conn{halted: true} = conn, _fun), do: conn
  defp run_if_not_halted(conn, fun), do: fun.(conn)
end
