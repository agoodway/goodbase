defmodule GoodBase.AnalyticsWeb.TrackingPlug do
  @moduledoc """
  Runs GoodAnalytics' tracking plug on every browser page
  (`config :goodbase_web, :browser_plugs`): it sets the visitor's identity
  cookies, classifies the traffic source and assigns `:ga_signals`.

  That plug also sets `referrer-policy: no-referrer-when-downgrade`, which
  sends the full URL of a page, account slugs and token paths included, to
  every site it links to. This plug puts back the policy
  `put_secure_browser_headers` set, `strict-origin-when-cross-origin`.
  """
  @behaviour Plug

  alias GoodAnalytics.Core.Tracking.Plug, as: Tracking

  @referrer_policy "strict-origin-when-cross-origin"

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn
    |> Tracking.call(Tracking.init([]))
    |> Plug.Conn.put_resp_header("referrer-policy", @referrer_policy)
  end
end
