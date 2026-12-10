defmodule GoodBase.IssuesWeb.Plugs.Static do
  @moduledoc """
  Pre-parser endpoint plug serving `apps/goodbase_issues/priv/static/js` under
  `/gi/js`.

  Short-circuits immediately for non-`/gi/js` paths and caches the initialized
  `Plug.Static` options in `:persistent_term` so `EndpointPlugs` does not run
  `Plug.Static.init/1` on every request.
  """
  @behaviour Plug

  @cache_key {__MODULE__, :static_opts}

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["gi", "js" | _rest]} = conn, _opts) do
    Plug.Static.call(conn, static_opts())
  end

  def call(conn, _opts), do: conn

  defp static_opts do
    case :persistent_term.get(@cache_key, nil) do
      nil ->
        opts =
          Plug.Static.init(
            at: "/gi/js",
            from: {:goodbase_issues, "priv/static/js"},
            gzip: false,
            only: ~w(reporter.js)
          )

        :persistent_term.put(@cache_key, opts)
        opts

      opts ->
        opts
    end
  end
end
