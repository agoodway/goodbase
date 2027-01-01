defmodule GoodBaseWeb.CorrelationHook do
  @moduledoc """
  Gives each connected LiveView a `request_id` in its Logger metadata.

  Phoenix sets `request_id` only in the process that handles an HTTP
  request. A connected LiveView runs in its own process, so without this
  hook nothing it does shares an id. With it, every debug log entry and log
  line one LiveView session produces carries the same id.

  `use GoodBaseWeb, :live_view` installs it. A user app's own web module
  adds `on_mount GoodBaseWeb.CorrelationHook` to get the same behaviour.
  """

  @doc "Marks only locally generated HTTP request IDs as trusted for operation events."
  @spec generate_request_id() :: String.t()
  def generate_request_id do
    id = Plug.RequestId.generate()
    Logger.metadata(goodbase_correlation_id: id)
    id
  end

  @doc """
  Sets a fresh `request_id` when the socket is connected and none is set.
  """
  def on_mount(:default, _params, _session, socket) do
    if Phoenix.LiveView.connected?(socket) and is_nil(Logger.metadata()[:request_id]) do
      id = generate()
      Logger.metadata(request_id: id, goodbase_correlation_id: id)
    end

    {:cont, socket}
  end

  # 12 random bytes encode to exactly 16 URL-safe characters.
  defp generate, do: 12 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
