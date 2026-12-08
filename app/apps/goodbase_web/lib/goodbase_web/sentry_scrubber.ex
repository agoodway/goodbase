defmodule GoodBaseWeb.SentryScrubber do
  @moduledoc """
  Keeps OAuth secrets out of the request data `Sentry.PlugContext` attaches
  to an event.

  The body scrubber applies the same filter as the logs,
  `config :phoenix, :filter_parameters` (any key containing one of its
  strings, such as `token`, `code` or `secret`), then Sentry's default
  scrubber. Headers keep Sentry's default, which drops `authorization` and
  `cookie`.
  """

  @doc "The request params with filtered keys replaced. For `Sentry.PlugContext`'s `:body_scrubber`."
  @spec body_scrubber(Plug.Conn.t()) :: map()
  def body_scrubber(%Plug.Conn{} = conn) do
    filtered =
      case conn.params do
        %Plug.Conn.Unfetched{} -> %{}
        params -> Phoenix.Logger.filter_values(params)
      end

    Sentry.PlugContext.default_body_scrubber(%{conn | params: filtered})
  end
end
