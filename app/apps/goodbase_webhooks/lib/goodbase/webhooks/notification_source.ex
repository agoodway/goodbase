defmodule GoodBase.Webhooks.NotificationSource do
  @moduledoc """
  Notifications about webhook endpoints. List this module under
  `config :goodbase, GoodBase.Notifications, sources: [...]` when turning
  webhooks on.

  `webhooks:endpoint_disabled` goes to the account's members with
  `webhooks:manage` when an endpoint is disabled because it answered 410 or
  failed every delivery for 5 days.
  """

  @behaviour GoodBase.Notifications.Source

  import Ecto.Query

  alias GoodBase.Authorization
  alias GoodBase.Notifications.Kind
  alias GoodBase.Repo
  alias GoodBase.Webhooks.Endpoint

  @impl true
  @doc "Returns `\"webhooks\"`."
  @spec key() :: String.t()
  def key, do: "webhooks"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Webhooks"

  @impl true
  @doc "Returns the webhook kinds."
  @spec kinds() :: [Kind.t()]
  def kinds do
    [
      %Kind{
        name: "webhooks:endpoint_disabled",
        label: "A webhook endpoint was disabled",
        description: "An endpoint stopped receiving events: it is gone or kept failing.",
        permission: "webhooks:manage",
        defaults: %{in_app: :immediate, email: :immediate, push: :immediate}
      }
    ]
  end

  @impl true
  @doc "Renders a webhook notification for its reader."
  @spec render(GoodBase.Notifications.Notification.t(), GoodBase.Accounts.Scope.t()) ::
          GoodBase.Notifications.Source.rendered()
  def render(%{kind: "webhooks:endpoint_disabled", params: params}, scope) do
    url = if is_binary(params["url"]), do: params["url"], else: "A webhook endpoint"

    body =
      case params["reason"] do
        "gone" -> "It answered 410 Gone, so no more events are sent to it."
        "failing" -> "Every delivery to it failed for 5 days, so no more events are sent to it."
        _ -> nil
      end

    %{title: "#{url} was disabled", body: body, path: endpoint_path(params, scope)}
  end

  defp endpoint_path(%{"endpoint_id" => id}, scope) when is_binary(id) do
    with true <- Authorization.can?(scope, "webhooks:view"),
         {:ok, uuid} <- Ecto.UUID.cast(id),
         true <-
           Repo.exists?(
             from e in Endpoint, where: e.id == ^uuid and e.account_id == ^scope.account.id
           ) do
      "/dashboard/accounts/#{scope.account.slug}/webhooks/#{uuid}"
    else
      _ -> nil
    end
  end

  defp endpoint_path(_params, _scope), do: nil
end
