defmodule GoodBase.IssuesWeb.Plugs.CloudIPBlocker do
  @moduledoc """
  Plug that blocks requests originating from known cloud provider IP ranges
  stored in `GoodBase.Issues.CloudIPBlocker.Store`.

  Resolves the client IP through `GoodBaseWeb.ClientIP.resolve/1`, honoring the
  deployment's configured trusted proxy headers and CIDRs without requiring an
  external IP-rewriting plug.

  Mount via `:pre_parser_plugs` in `config/config.exs` (opt-in; off by default):

      config :goodbase_web, :pre_parser_plugs,
        issues_cloud_ip_blocker: {GoodBase.IssuesWeb.Plugs.CloudIPBlocker, []}

  ## Options

    * `:on_missing_cloud_ips` — behaviour when no IP trie is loaded yet.
      `:block` (default) rejects requests; `:allow` lets them through.
    * `:blocked_status` — HTTP status for blocked requests (default `403`).
    * `:blocked_body` — response body for blocked requests (default `"Forbidden"`).
  """

  @behaviour Plug

  import Plug.Conn

  alias GoodBase.Issues.CloudIPBlocker.Store
  alias GoodBaseWeb.ClientIP

  @valid_missing_opts [:allow, :block]

  @impl Plug
  def init(opts) do
    on_missing = Keyword.get(opts, :on_missing_cloud_ips, :block)

    unless on_missing in @valid_missing_opts do
      raise ArgumentError,
            "invalid :on_missing_cloud_ips option #{inspect(on_missing)}, " <>
              "expected one of #{inspect(@valid_missing_opts)}"
    end

    %{
      on_missing_cloud_ips: on_missing,
      blocked_status: Keyword.get(opts, :blocked_status, 403),
      blocked_body: Keyword.get(opts, :blocked_body, "Forbidden")
    }
  end

  @impl Plug
  def call(conn, opts) do
    client_ip = ClientIP.resolve(conn)

    case Store.lookup(client_ip) do
      nil -> handle_missing_trie(conn, opts)
      true -> block(conn, opts)
      false -> conn
    end
  end

  defp handle_missing_trie(conn, %{on_missing_cloud_ips: :block} = opts), do: block(conn, opts)
  defp handle_missing_trie(conn, _opts), do: conn

  defp block(conn, opts) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(opts.blocked_status, opts.blocked_body)
    |> halt()
  end
end
