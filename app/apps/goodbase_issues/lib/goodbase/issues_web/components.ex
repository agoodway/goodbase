defmodule GoodBase.IssuesWeb.Components do
  @moduledoc """
  Function components registered into `GoodBaseWeb` layout hooks.

  `browser_reporter_meta/1` renders a `<meta name="goodissues-reporter">` tag
  and loads `/gi/js/reporter.js` with `defer`, requiring no inline JavaScript.
  """
  use Phoenix.Component

  alias GoodBase.Issues.Config

  @doc "Renders the browser error reporter `<meta>` config and script tag when enabled."
  attr :current_scope, :map, default: nil
  attr :current_account, :map, default: nil

  def browser_reporter_meta(assigns) do
    enabled? =
      Config.browser_enabled?() and (Config.local_enabled?() or Config.cloud_configured?())

    assigns =
      assign(assigns,
        enabled?: enabled?,
        meta_content:
          if(enabled?,
            do: encode_config(assigns.current_scope, assigns.current_account),
            else: nil
          )
      )

    ~H"""
    <meta :if={@enabled?} name="goodissues-reporter" content={@meta_content} />
    <script :if={@enabled?} defer type="text/javascript" src="/gi/js/reporter.js">
    </script>
    """
  end

  defp encode_config(current_scope, current_account) do
    context =
      %{}
      |> maybe_put("user_id", user_id(current_scope))
      |> maybe_put("account_id", account_id(current_scope, current_account))

    payload =
      %{"endpoint" => "/gi/errors"}
      |> maybe_put("release", Config.release())
      |> maybe_put("context", if(map_size(context) > 0, do: context, else: nil))

    Jason.encode!(payload)
  end

  defp user_id(%{user: %{id: id}}) when is_binary(id), do: id
  defp user_id(_scope), do: nil

  defp account_id(_scope, %{id: id}) when is_binary(id), do: id
  defp account_id(%{account: %{id: id}}, _account) when is_binary(id), do: id
  defp account_id(_scope, _account), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
