defmodule GoodBase.FakeAPNs do
  @moduledoc "Local Req transport for APNs. Tests can set a response by request path."

  @doc false
  def run(request) do
    send(self(), {:apns, request.url.path, request})

    case Process.get(request.url.path, Req.Response.new(status: 200)) do
      respond when is_function(respond, 0) -> {request, respond.()}
      response -> {request, response}
    end
  end
end
